//! What a client gets, and what the request inspector keeps, for every way a request can end.
use super::*;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

/// An HTTP/1.1 connection to an origin that answers with what it was sent.
async fn origin() -> Sender {
    let (client, server) = tokio::io::duplex(64 * 1024);
    tokio::spawn(async move {
        let service = hyper::service::service_fn(|request: Request<Incoming>| async move {
            let (parts, body) = request.into_parts();
            let seen: Vec<_> = ["x-added", "accept-encoding", "connection", "te", "host"].iter().filter(|h| parts.headers.contains_key(**h)).copied().collect();
            let body = body.collect().await.unwrap().to_bytes();
            let text = format!("origin {} {} {seen:?} {}", parts.method, parts.uri, String::from_utf8_lossy(&body));
            let mut response = Response::builder().header("server", "origin").header("keep-alive", "timeout=5");
            if parts.uri.path().ends_with("/encoded") {
                response = response.header(header::CONTENT_ENCODING, "br");
            }
            Ok::<_, Infallible>(response.body(full(text.into_bytes())).unwrap())
        });
        let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
    });
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
    tokio::spawn(connection);
    // Only a ready connection is taken from the pool.
    sender.ready().await.unwrap();
    Sender::H1(sender)
}

fn session(config: &str, scripts: [&str; 2], host: &str, port: u16) -> Session {
    // A request that misses the pooled connection must fail here, not reach the network.
    let mut text = format!("[Host]\n*.example = 127.0.0.1\n{config}");
    for (kind, source) in ["request", "response"].iter().zip(scripts) {
        if !source.is_empty() {
            text = format!("[Script]\n{kind} = type=http-{kind}, script-path={kind}.js, pattern=.\n{text}");
        }
    }
    let mut cfg = crate::config::Config::parse(&text).unwrap();
    for script in &mut cfg.scripts {
        script.source = Some(scripts[usize::from(script.name == "response")].into());
    }
    Session::new(Arc::new(Router::new(&cfg).unwrap()), ConnInfo::new(Proto::Http, None, None, 0), "http", Target::new(host, port))
}

fn headers(headers: &HeaderMap) -> String {
    let mut lines: Vec<_> = headers.iter().filter(|(k, _)| *k != header::DATE).map(|(k, v)| format!("{k}={}", v.to_str().unwrap())).collect();
    lines.sort();
    lines.join(" ")
}

/// `<status> <headers> | <body>` of the answer to one request, then what the inspector has of it:
/// `<url> <status> <script outcomes> req=<body> resp=<body> <error>`, or `-` without a record.
async fn ask(config: &str, scripts: [&str; 2], request: Request<Body>) -> [String; 2] {
    let host = request.uri().host().unwrap().to_string();
    let session = session(config, scripts, &host, 80);
    let origin = origin().await;
    session.pool.lock().insert(format!("DIRECT|http|{host}:80|any"), vec![origin]);
    let answer = match session.forward(request).await {
        Ok(response) => {
            let (parts, body) = response.into_parts();
            let body = body.collect().await.unwrap().to_bytes();
            format!("{} {} | {}", parts.status.as_u16(), headers(&parts.headers), String::from_utf8_lossy(&body))
        }
        Err(error) => format!("error: {error:#}"),
    };
    [answer, inspected(&format!("http://{host}/"))]
}

fn inspected(prefix: &str) -> String {
    let record = crate::conns::recent().into_iter().rev().find(|r| r.url.as_deref().is_some_and(|url| url.starts_with(prefix)));
    let Some(exchange) = record.and_then(|r| crate::conns::http(r.id)) else { return "-".into() };
    let text = |capture: &crate::conns::BodyCapture| String::from_utf8_lossy(&capture.snapshot().bytes).into_owned();
    let by: Vec<_> = exchange.rewrites.iter().map(|r| r.section).collect();
    format!(
        "{}{} {:?} {:?} req={:?} resp={:?} {:?}",
        if by.is_empty() { String::new() } else { format!("{} > ", by.join(", ")) },
        exchange.url,
        exchange.status,
        exchange.scripts.iter().map(|s| s.outcome.as_str()).collect::<Vec<_>>(),
        text(&exchange.request_body),
        text(&exchange.response_body),
        exchange.error
    )
}

fn get(url: &str) -> Request<Body> {
    Request::get(url).body(full(vec![])).unwrap()
}

fn head(url: &str) -> Request<Body> {
    Request::head(url).body(full(vec![])).unwrap()
}

const DIRECT: &str = "[Rule]\nFINAL,DIRECT\n";

const REWRITES: &str = "[URL Rewrite]\n^http://u1\\.example/found http://to.example/x 302\n/gone _ reject\n/image _ reject-img\n/dict _ reject-dict\n^http://([a-z0-9]+)\\.example/old http://$1.example/new header\n[Rule]\nFINAL,DIRECT\n";
const LOCAL: &str = "[Map Local]\n/text data-type=text, data=\"hello\", header=\"X-Local:1|Content-Type:text/plain\"\n/none data-type=text, data=\"\", status-code=204\n[Header Rewrite]\nhttp-response . header-add X-Added yes\n[Rule]\nFINAL,DIRECT\n";
const BODIES: &str = "[Header Rewrite]\nhttp-request . header-add X-Added yes\nhttp-response . header-del Server\n[Body Rewrite]\nhttp-request . in IN\nhttp-response . origin ORIGIN\n[Rule]\nFINAL,DIRECT\n";
const MOCK: &str = "$done({response:{status:201,headers:{X:'mock'},body:'origin mock'}});";

fn post(url: &str) -> Request<Body> {
    Request::post(url)
        .header("accept-encoding", "gzip")
        .header("te", "trailers")
        .header("connection", "close")
        .header("content-length", "2")
        .body(full(b"in".to_vec()))
        .unwrap()
}

#[tokio::test]
async fn a_rewrite_or_a_local_file_answers_without_an_origin() {
    assert_eq!(
        ask(REWRITES, ["", ""], get("http://u1.example/found")).await,
        ["302 location=http://to.example/x | ", r#"URL Rewrite > http://u1.example/found Some(302) [] req="" resp="" None"#],
        "found"
    );
    assert_eq!(
        ask(REWRITES, ["", ""], get("http://u2.example/gone")).await,
        ["404 content-length=0 | ", r#"URL Rewrite > http://u2.example/gone Some(404) [] req="" resp="" None"#],
        "gone"
    );
    assert_eq!(
        ask(REWRITES, ["", ""], head("http://u3.example/image")).await,
        ["200 content-length=43 content-type=image/gif | ", r#"URL Rewrite > http://u3.example/image Some(200) [] req="" resp="" None"#],
        "image head"
    );
    assert_eq!(
        ask(REWRITES, ["", ""], get("http://u4.example/dict")).await,
        ["200 content-length=2 content-type=application/json | {}", r#"URL Rewrite > http://u4.example/dict Some(200) [] req="" resp="{}" None"#],
        "dict"
    );
    assert_eq!(
        ask(REWRITES, ["", ""], get("http://u5.example/old")).await,
        [
            r#"200 content-length=25 server=origin | origin GET /new ["host"] "#,
            r#"URL Rewrite > http://u5.example/new Some(200) [] req="" resp="origin GET /new [\"host\"] " None"#
        ],
        "old"
    );
    assert_eq!(
        ask(LOCAL, ["", ""], get("http://l1.example/text")).await,
        [
            "200 content-length=5 content-type=text/plain x-added=yes x-local=1 | hello",
            r#"Map Local > http://l1.example/text Some(200) [] req="" resp="hello" None"#
        ],
        "local"
    );
    assert_eq!(
        ask(LOCAL, ["", ""], head("http://l2.example/text")).await,
        ["200 content-length=5 content-type=text/plain x-added=yes x-local=1 | ", r#"Map Local > http://l2.example/text Some(200) [] req="" resp="" None"#],
        "local head"
    );
    assert_eq!(
        ask(LOCAL, ["", ""], get("http://l3.example/none")).await,
        ["204 x-added=yes | ", r#"Map Local > http://l3.example/none Some(204) [] req="" resp="" None"#],
        "local none"
    );
}

#[tokio::test]
async fn an_answer_given_here_is_listed_with_its_entry_and_no_route() {
    let config = format!("[URL Rewrite]\n^http://a1\\.example/(.*) http://a2.example/$1 header\nenabled=false . _ reject\n{LOCAL}");
    let session = session(&config, ["", ""], "a1.example", 80);
    let response = session.forward(post("http://a1.example/text")).await.unwrap();
    assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "hello");
    let record = crate::conns::recent().into_iter().rev().find(|r| r.url.as_deref() == Some("http://a2.example/text")).unwrap();
    assert_eq!((record.rule.as_str(), record.outbound.as_str(), record.target.as_str()), ("Map Local", "LOCAL-ANSWER", "a2.example:80"));
    assert!(record.remote.address.is_none() && record.traffic.rates().is_none(), "nothing was dialled, and it is over");
    let exchange = crate::conns::http(record.id).unwrap();
    assert_eq!(exchange.rewrites.iter().map(|r| r.entry.split(' ').next().unwrap()).collect::<Vec<_>>(), ["^http://a1\\.example/(.*)", "/text"]);
    // The upload is read beside the answer.
    while exchange.request_body.total() < 2 {
        tokio::task::yield_now().await;
    }
    assert_eq!(exchange.request_body.snapshot().bytes, b"in");
}

/// A chunked upload has no length to go by, so it can only be told by reading it.
#[tokio::test]
async fn an_unread_upload_is_never_shown_as_empty_or_whole() {
    let chunks = |chunks: Vec<&'static str>| {
        let frames = chunks.into_iter().map(|c| Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from(c))));
        futures_util::stream::iter(frames.collect::<Vec<_>>())
    };
    let kept = crate::conns::BodyCapture::default();
    answered::read_upload(http_body_util::StreamBody::new(chunks(vec!["a=1", "&b=2"])).boxed(), kept.clone(), Duration::from_secs(5)).await;
    let body = kept.snapshot();
    assert_eq!((body.bytes.as_slice(), body.truncated()), (&b"a=1&b=2"[..], false));

    let stalled = |sent| http_body_util::StreamBody::new(futures_util::StreamExt::chain(chunks(sent), futures_util::stream::pending())).boxed();
    for (sent, seen) in [(vec!["a=1"], 3), (vec![], 0)] {
        let kept = crate::conns::BodyCapture::default();
        answered::read_upload(stalled(sent), kept.clone(), Duration::from_millis(20)).await;
        let body = kept.snapshot();
        assert_eq!((body.bytes.len(), body.truncated()), (seen, true));
    }
}

#[tokio::test]
async fn headers_and_bodies_are_rewritten_on_the_way_through() {
    assert_eq!(
        ask(DIRECT, ["", ""], post("http://p1.example/a?b=1")).await,
        [
            r#"200 content-length=49 server=origin | origin POST /a?b=1 ["accept-encoding", "host"] in"#,
            r#"http://p1.example/a?b=1 Some(200) [] req="in" resp="origin POST /a?b=1 [\"accept-encoding\", \"host\"] in" None"#
        ],
        "plain"
    );
    assert_eq!(
        ask(BODIES, ["", ""], post("http://b1.example/a")).await,
        [
            r#"200  | ORIGIN POST /a ["x-added", "host"] IN"#,
            r#"http://b1.example/a Some(200) [] req="IN" resp="ORIGIN POST /a [\"x-added\", \"host\"] IN" None"#
        ],
        "bodies"
    );
    assert_eq!(
        ask(BODIES, ["", ""], post("http://b2.example/encoded")).await,
        [
            r#"200 content-encoding=br content-length=43 | origin POST /encoded ["x-added", "host"] IN"#,
            r#"http://b2.example/encoded Some(200) [] req="IN" resp="origin POST /encoded [\"x-added\", \"host\"] IN" None"#
        ],
        "encoded"
    );
    assert_eq!(
        ask("[Rule]\nFINAL,REJECT\n", ["", ""], get("http://r1.example/")).await,
        ["403  | ", r#"http://r1.example/ Some(403) [] req="" resp="" Some("rejected by policy")"#],
        "reject"
    );
}

/// A body too large to hold is passed on as it came, both ways; the headers are still rewritten.
#[tokio::test]
async fn a_body_over_the_rewrite_limit_passes_through_unchanged() {
    let sent = "in".repeat(MAX_REWRITE_BODY / 2 + 1);
    let request = Request::post("http://b3.example/a").header("content-length", sent.len()).body(full(sent.clone().into_bytes())).unwrap();
    let [answer, record] = ask(BODIES, ["", ""], request).await;
    let expected = format!(r#"origin POST /a ["x-added", "host"] {sent}"#);
    assert_eq!(answer.split_once(" | ").unwrap(), (format!("200 content-length={}", expected.len()).as_str(), expected.as_str()));
    assert!(record.starts_with("http://b3.example/a Some(200) []") && record.ends_with("None"), "{}", &record[..60]);
}

#[tokio::test]
async fn a_script_may_change_answer_or_stop_a_request() {
    assert_eq!(
        ask(BODIES, [MOCK, ""], get("http://m1.example/a")).await,
        ["201 x=mock | ORIGIN mock", r#"http://m1.example/a Some(201) ["done"] req="" resp="ORIGIN mock" None"#],
        "mock"
    );
    assert_eq!(
        ask(BODIES, [MOCK, "$done({status:202});"], get("http://m2.example/a")).await,
        ["202 x=mock | ORIGIN mock", r#"http://m2.example/a Some(202) ["done", "done"] req="" resp="ORIGIN mock" None"#],
        "mock response"
    );
    assert_eq!(
        ask(DIRECT, [MOCK, "$done({abort:true});"], get("http://m3.example/a")).await,
        [
            "error: response: response aborted by script",
            r#"http://m3.example/a None ["done", "aborted"] req="" resp="" Some("response: response aborted by script")"#
        ],
        "mock abort"
    );
    assert_eq!(
        ask(DIRECT, ["$done({headers:{X:'1'}});", "$done({status:203,headers:{Y:'2'}});"], get("http://s1.example/a")).await,
        [r#"203 y=2 | origin GET /a ["host"] "#, r#"http://s1.example/a Some(203) ["done", "done"] req="" resp="origin GET /a [\"host\"] " None"#],
        "scripts"
    );
    assert_eq!(
        ask(DIRECT, ["$done({abort:true});", ""], get("http://s2.example/a")).await,
        ["error: request: request aborted by script", r#"http://s2.example/a None ["aborted"] req="" resp="" Some("request: request aborted by script")"#],
        "request abort"
    );
    assert_eq!(
        ask(DIRECT, ["", "$done({abort:true});"], get("http://s3.example/a")).await,
        [
            "error: response: response aborted by script",
            r#"http://s3.example/a Some(200) ["aborted"] req="" resp="" Some("response: response aborted by script")"#
        ],
        "response abort"
    );
    assert_eq!(
        ask(DIRECT, ["$done({url:'http://s4.example/moved'});", ""], get("http://s4.example/a")).await,
        [
            r#"200 content-length=27 server=origin | origin GET /moved ["host"] "#,
            r#"http://s4.example/moved Some(200) ["done"] req="" resp="origin GET /moved [\"host\"] " None"#
        ],
        "script url"
    );
}

#[tokio::test]
async fn an_unreachable_origin_is_an_error_the_inspector_keeps() {
    let closed = std::net::TcpListener::bind("127.0.0.1:0").unwrap().local_addr().unwrap().port();
    let session = session(DIRECT, ["", ""], "127.0.0.1", closed);
    let url = format!("http://127.0.0.1:{closed}/none");
    let error = session.forward(get(&url)).await.unwrap_err();
    assert!(format!("{error:#}").contains("refused"), "{error:#}");
    let record = inspected(&url);
    assert!(record.contains(" None [] ") && record.contains("refused"), "{record}");
    let answer = session.handle(get(&url)).await.unwrap();
    assert_eq!(answer.status(), StatusCode::BAD_GATEWAY);
}

#[tokio::test]
async fn an_upgraded_connection_is_relayed_both_ways() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let peer = tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(stream.read_u8().await.unwrap());
        }
        stream.write_all(b"HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\nupgrade: echo\r\n\r\n").await.unwrap();
        let mut data = [0; 4];
        stream.read_exact(&mut data).await.unwrap();
        stream.write_all(&data).await.unwrap();
        String::from_utf8(head).unwrap().to_ascii_lowercase()
    });
    let session = Arc::new(session(DIRECT, ["", ""], "127.0.0.1", port));
    let (client, server) = tokio::io::duplex(16 * 1024);
    tokio::spawn(serve_http(TokioIo::new(server), session, false));
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
    tokio::spawn(connection.with_upgrades());
    let url = format!("http://127.0.0.1:{port}/ws");
    let request = Request::get(&url).header("connection", "upgrade").header("upgrade", "echo").body(full(vec![])).unwrap();
    let response = sender.send_request(request).await.unwrap();
    assert_eq!(response.status(), StatusCode::SWITCHING_PROTOCOLS);
    assert_eq!(response.headers()["upgrade"], "echo");
    let mut stream = TokioIo::new(hyper::upgrade::on(response).await.unwrap());
    stream.write_all(b"ping").await.unwrap();
    let mut echoed = [0; 4];
    stream.read_exact(&mut echoed).await.unwrap();
    assert_eq!(&echoed, b"ping");
    let head = peer.await.unwrap();
    assert!(head.contains("upgrade: echo") && head.contains("connection: upgrade"), "{head}");
    assert_eq!(inspected(&url), format!("{url} Some(101) [] req=\"\" resp=\"\" None"));
}

#[tokio::test]
async fn script_http_order_reroutes_url_and_rewrites_gzip_through_a_memory_origin() {
    let mut cfg=crate::config::Config::parse("[Script]\nreq=type=http-request,script-path=req.js,pattern=example,requires-body=true\nres=type=http-response,script-path=res.js,pattern=example,requires-body=true\n[URL Rewrite]\n^http://example\\.com/before http://example.com/rewritten header\n[Header Rewrite]\nhttp-request ^http://example\\.com/ header-add X-Order static\nhttp-response ^http://example\\.com/ header-add X-Order static\n[Body Rewrite]\nhttp-request ^http://example\\.com/ script static\nhttp-response ^http://example\\.com/ script static\n[Rule]\nFINAL,DIRECT\n").unwrap();
    cfg.scripts[0].source=Some("if(!$request.url.endsWith('/rewritten'))throw Error('URL order');$done({url:$request.url.replace('/rewritten','/script'),headers:{'X-Order':'script'},body:'script'});".into());
    cfg.scripts[1].source = Some("$done({headers:{'X-Order':'script'},body:$response.body.replace('before','script')});".into());
    let router = Arc::new(Router::new(&cfg).unwrap());
    let (client, server) = tokio::io::duplex(16384);
    let peer = tokio::spawn(async move {
        let service = hyper::service::service_fn(|request: Request<Incoming>| async move {
            assert_eq!(request.uri().path(), "/script");
            assert_eq!(request.headers().get_all("X-Order").iter().count(), 2);
            assert!(!request.headers().contains_key(header::ACCEPT_ENCODING));
            assert_eq!(request.into_body().collect().await.unwrap().to_bytes(), "static");
            use std::io::Write;
            let mut zip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
            zip.write_all(b"before").unwrap();
            Ok::<_, std::convert::Infallible>(Response::builder().header(header::CONTENT_ENCODING, "gzip").body(full(zip.finish().unwrap())).unwrap())
        });
        let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
    });
    let (sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
    let driver = tokio::spawn(connection);
    let session = Session::new(router, ConnInfo::new(Proto::Http, None, None, 0), "http", Target::new("example.com", 80));
    session.pool.lock().insert("DIRECT|http|example.com:80|any".into(), vec![Sender::H1(sender)]);
    let req = Request::post("http://example.com/before").header(header::ACCEPT_ENCODING, "gzip").body(full(b"input".to_vec())).unwrap();
    let response = session.forward(req).await.unwrap();
    assert_eq!(response.headers().get_all("X-Order").iter().count(), 2);
    assert!(!response.headers().contains_key(header::CONTENT_ENCODING));
    assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "static");
    let record = crate::conns::recent().into_iter().find(|r| r.url.as_deref() == Some("http://example.com/script")).unwrap();
    let exchange = crate::conns::http(record.id).unwrap();
    assert_eq!(exchange.scripts.len(), 2);
    assert_eq!(exchange.request_body.snapshot().bytes, b"static");
    assert_eq!(exchange.response_body.snapshot().bytes, b"static");
    drop(session);
    driver.abort();
    peer.await.unwrap();
}

#[tokio::test]
async fn script_abort_closes_the_http_service_and_keeps_its_execution_record() {
    let mut cfg = crate::config::Config::parse("[Script]\na=type=http-request,script-path=a.js,pattern=example\n[Rule]\nFINAL,DIRECT\n").unwrap();
    cfg.scripts[0].source = Some("$done({abort:true});".into());
    let router = Arc::new(Router::new(&cfg).unwrap());
    let session = Arc::new(Session::new(router, ConnInfo::default(), "http", Target::new("abort.example", 80)));
    let (client, server) = tokio::io::duplex(16384);
    let service = tokio::spawn(serve_http(TokioIo::new(server), session, false));
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
    let driver = tokio::spawn(connection);
    let req = Request::get("http://abort.example/request").body(full(vec![])).unwrap();
    assert!(sender.send_request(req).await.is_err());
    assert!(service.await.unwrap().is_err());
    driver.abort();
    let record = crate::conns::recent().into_iter().find(|r| r.url.as_deref() == Some("http://abort.example/request")).unwrap();
    let exchange = crate::conns::http(record.id).unwrap();
    assert_eq!(exchange.scripts[0].outcome, "aborted");
}

#[tokio::test]
async fn an_origin_tls_failure_is_recorded_as_target_tls() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let peer = tokio::spawn(async move {
        let (mut wire, _) = listener.accept().await.unwrap();
        let mut hello = [0; 1024];
        let _ = wire.read(&mut hello).await;
        wire.write_all(b"HTTP/1.1 400 Plaintext\r\n\r\n").await.unwrap();
    });
    let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
    let target = Target::new("127.0.0.1", port);
    let context = ConnInfo::new(Proto::Https, None, None, 443).with_process("k4-mitm-tls");
    let decision = router.decide_logged(&target, &context).await.unwrap();
    let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
    assert!(session.connect(&decision, &target, &context, true, false).await.is_err());
    assert_eq!(
        *decision.traffic.failure.lock(),
        Some(crate::connection_failure::Failure::new(crate::connection_failure::Code::Tls, crate::connection_failure::Stage::Target))
    );
    assert!(decision.traffic.ended_ms.load(std::sync::atomic::Ordering::Relaxed) > 0);
    peer.await.unwrap();
}

#[tokio::test]
async fn upstream_setup_deadline_closes_stalled_proxy_and_origin_tls() {
    use tokio::io::AsyncReadExt;
    for stalled_open in [false, true] {
        let (client, mut server) = tokio::io::duplex(4096);
        let router = Arc::new(Router::new(&crate::config::Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap());
        let target = Target::new("origin.test", 443);
        let session = Session::new(router, ConnInfo::new(Proto::Https, None, None, 443), "https", target.clone());
        let peer = tokio::spawn(async move {
            let mut bytes = Vec::new();
            server.read_to_end(&mut bytes).await.unwrap();
            assert_eq!(bytes.is_empty(), stalled_open, "origin TLS starts only after outbound setup");
        });
        let opening = async move {
            if stalled_open {
                std::future::pending::<()>().await;
            }
            Ok(Some(Box::new(client) as BoxStream))
        };
        let result = session.setup_upstream(opening, &target, true, false, Duration::from_millis(60)).await;
        assert!(matches!(result, Err(ref error) if error.to_string().contains("setup timed out")));
        let failure = crate::connection_failure::Failure::of(
            result.as_ref().err().unwrap(),
            crate::connection_failure::Stage::Node,
            crate::connection_failure::Code::Failed,
        );
        assert_eq!(failure.code, crate::connection_failure::Code::Timeout);
        assert_eq!(failure.stage, if stalled_open { crate::connection_failure::Stage::Node } else { crate::connection_failure::Stage::Target });
        tokio::time::timeout(Duration::from_secs(2), peer).await.expect("timing out drops the upstream socket").unwrap();
    }
}

async fn test_sender(h2: bool, stream: tokio::io::DuplexStream) -> Sender {
    let io = TokioIo::new(stream);
    if h2 {
        let (sender, connection) = hyper::client::conn::http2::handshake(TokioExecutor::new(), io).await.unwrap();
        tokio::spawn(connection);
        Sender::H2(sender)
    } else {
        let (sender, connection) = hyper::client::conn::http1::handshake(io).await.unwrap();
        tokio::spawn(connection);
        Sender::H1(sender)
    }
}

async fn test_send(sender: &mut Sender, body: Body, timeout: Duration) -> Result<Response<Incoming>> {
    let (body, uploaded) = upload_body(body);
    let request = Request::post("http://test/upload").header(header::HOST, "test").body(body).unwrap();
    response_headers(
        async {
            match sender {
                Sender::H1(sender) => sender.send_request(request).await,
                Sender::H2(sender) => sender.send_request(request).await,
            }
        },
        uploaded,
        timeout,
    )
    .await
}

#[tokio::test]
async fn silent_response_headers_time_out_for_http1_and_http2() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|request: Request<Incoming>| async {
            request.into_body().collect().await.unwrap();
            std::future::pending::<Result<Response<Body>, Infallible>>().await
        });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let result = test_send(&mut sender, full(b"uploaded".to_vec()), Duration::from_millis(60)).await;
        assert!(matches!(result, Err(ref error) if error.to_string().contains("response headers timed out")));
        drop(sender);
        peer.abort();
    }
}

#[tokio::test]
async fn response_deadline_excludes_slow_uploads_and_streaming_responses() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|request: Request<Incoming>| async {
            let body = request.into_body().collect().await.unwrap().to_bytes();
            assert_eq!(body, "slow upload");
            // Headers arrive immediately, but the response body takes longer
            // than the header budget and must still be delivered completely.
            let stream = futures_util::stream::once(async {
                tokio::time::sleep(Duration::from_millis(120)).await;
                Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow response")))
            });
            Ok::<_, Infallible>(Response::new(http_body_util::StreamBody::new(stream).boxed()))
        });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let stream = futures_util::stream::once(async {
            tokio::time::sleep(Duration::from_millis(120)).await;
            Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from_static(b"slow upload")))
        });
        let upload = http_body_util::StreamBody::new(stream).boxed();
        let response = test_send(&mut sender, upload, Duration::from_millis(60)).await.unwrap();
        assert_eq!(response.into_body().collect().await.unwrap().to_bytes(), "slow response");
        drop(sender);
        peer.abort();
    }
}

#[tokio::test]
async fn early_response_does_not_wait_for_upload_completion() {
    for h2 in [false, true] {
        let (client, server) = tokio::io::duplex(4096);
        let service = hyper::service::service_fn(|_request: Request<Incoming>| async { Ok::<_, Infallible>(simple(StatusCode::PAYLOAD_TOO_LARGE, None)) });
        let peer = tokio::spawn(async move {
            if h2 {
                let _ = hyper::server::conn::http2::Builder::new(TokioExecutor::new()).serve_connection(TokioIo::new(server), service).await;
            } else {
                let _ = hyper::server::conn::http1::Builder::new().serve_connection(TokioIo::new(server), service).await;
            }
        });
        let mut sender = test_sender(h2, client).await;
        let stream = futures_util::stream::pending::<Result<hyper::body::Frame<Bytes>, hyper::Error>>();
        let response =
            tokio::time::timeout(Duration::from_secs(1), test_send(&mut sender, http_body_util::StreamBody::new(stream).boxed(), Duration::from_millis(60)))
                .await
                .expect("an early reply does not wait for the upload")
                .unwrap();
        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
        drop(sender);
        peer.abort();
    }
}

/// Answers the next message held for `url` with `json`.
async fn at_breakpoint(url: &str, json: &str) -> serde_json::Value {
    loop {
        let list: serde_json::Value = serde_json::from_str(&shared().json()).unwrap();
        if let Some(held) = list["held"].as_array().unwrap().iter().find(|held| held["url"] == url) {
            assert!(shared().answer(held["id"].as_u64().unwrap(), json.as_bytes()).unwrap());
            return held.clone();
        }
        tokio::time::sleep(Duration::from_millis(5)).await;
    }
}

#[tokio::test]
async fn a_message_at_a_breakpoint_goes_on_as_a_person_left_it() {
    let _turn = crate::breakpoint::TURN.lock().await;
    let url = "http://pause.example/a";
    shared().set(br#"{"points":[{"pattern":"pause.example","request":true,"response":true}]}"#).unwrap();
    // "changed" as the request's body, "mine" as the response's.
    let person = async {
        let held = at_breakpoint(url, r#"{"action":"continue","method":"PUT","headers":[["x-added","1"]],"base64":"Y2hhbmdlZA=="}"#).await;
        assert_eq!((held["phase"].as_str(), held["method"].as_str()), (Some("request"), Some("POST")));
        let held = at_breakpoint(url, r#"{"action":"continue","status":418,"headers":[["x-mine","1"]],"base64":"bWluZQ=="}"#).await;
        assert_eq!((held["phase"].as_str(), held["status"].as_u64()), (Some("response"), Some(200)));
        let seen = base64::Engine::decode(&base64::engine::general_purpose::STANDARD, held["base64"].as_str().unwrap()).unwrap();
        assert!(String::from_utf8(seen).unwrap().contains(r#"origin PUT /a ["x-added", "host"] changed"#), "{held}");
    };
    let ([answer, inspected], ()) = tokio::join!(ask("[Rule]\nFINAL,DIRECT", ["", ""], post(url)), person);
    assert_eq!(answer, "418 content-length=4 x-mine=1 | mine");
    assert!(inspected.contains("Some(418)") && inspected.contains("changed") && inspected.contains("mine"), "{inspected}");

    let url = "http://pause.example/stopped";
    let ([answer, record], _) = tokio::join!(ask("[Rule]\nFINAL,DIRECT", ["", ""], post(url)), at_breakpoint(url, r#"{"action":"abort"}"#));
    assert!(answer.starts_with("403"), "{answer}");
    assert_eq!(record, format!(r#"{url} Some(403) [] req="in" resp="" Some("stopped at a breakpoint")"#), "listed, though it was never sent");
    shared().set(br#"{"points":[]}"#).unwrap();
}

/// What the inspector shows of a header is cut; what goes on is not.
#[tokio::test]
async fn headers_nobody_changed_leave_a_breakpoint_whole() {
    let _turn = crate::breakpoint::TURN.lock().await;
    let mut url = "http://long.example/a".to_string();
    shared().set(br#"{"points":[{"pattern":"long.example","request":true}]}"#).unwrap();
    let long = "c".repeat(6000);
    let request =
        Request::get(&url).header("cookie", &long).header("x-raw", HeaderValue::from_bytes(b"\xe9").unwrap()).header("x-a", "1").body(full(vec![])).unwrap();
    let held_url = url.clone();
    let person = async {
        loop {
            let list: serde_json::Value = serde_json::from_str(&shared().json()).unwrap();
            if let Some(held) = list["held"].as_array().unwrap().iter().find(|held| held["url"] == held_url) {
                let mut headers = held["headers"].clone();
                headers[2][1] = "2".into();
                let answer = serde_json::json!({"action": "continue", "headers": headers}).to_string();
                assert!(shared().answer(held["id"].as_u64().unwrap(), answer.as_bytes()).unwrap());
                return;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    };
    let place = shared().place(&url, Phase::Request).unwrap();
    let (paused, ()) = tokio::join!(hold_request(place, request, &mut url), person);
    let Paused::GoesOn(request) = paused.unwrap() else { panic!("stopped") };
    assert_eq!(
        (request.headers()["cookie"].len(), request.headers()["x-raw"].as_bytes(), &request.headers()["x-a"]),
        (6000, &b"\xe9"[..], &"2".parse().unwrap())
    );
    shared().set(br#"{"points":[]}"#).unwrap();
}

/// A long poll's answer or a slow upload may never be complete: it is held without its body, and
/// loses nothing of it.
#[tokio::test(start_paused = true)]
async fn a_body_that_does_not_end_does_not_keep_its_message() {
    let _turn = crate::breakpoint::TURN.lock().await;
    let points = br#"{"points":[{"pattern":"stream.example","response":true}]}"#;
    let place = || shared().place("http://stream.example/", Phase::Response).unwrap();
    let endless = |sent: &'static str| {
        let first = futures_util::stream::iter([Ok::<_, hyper::Error>(hyper::body::Frame::data(Bytes::from(sent)))]);
        http_body_util::StreamBody::new(futures_util::StreamExt::chain(first, futures_util::stream::pending())).boxed()
    };
    let read = |kind: &'static str| async move {
        let headers = HeaderMap::from_iter([(header::CONTENT_TYPE, HeaderValue::from_static(kind))]);
        let started = tokio::time::Instant::now();
        let (bytes, mut body) =
            tokio::time::timeout(Duration::from_secs(60), body_to_hold(&place(), &headers, endless("data: 1"))).await.expect("ends").unwrap();
        assert!(bytes.is_none());
        assert_eq!(body.frame().await.unwrap().unwrap().into_data().unwrap(), "data: 1");
        started.elapsed()
    };
    shared().set(points).unwrap();
    assert_eq!(read("text/event-stream; charset=utf-8").await, Duration::ZERO);
    assert!(read("application/json").await <= Duration::from_secs(6));
    // Nobody reads the breakpoints any more: the same as removing them.
    let removed = async {
        tokio::time::sleep(Duration::from_millis(100)).await;
        shared().set(br#"{"points":[]}"#).unwrap();
    };
    let (took, ()) = tokio::join!(read("application/json"), removed);
    assert!(took < Duration::from_secs(1), "{took:?}");
}

/// The app sent these itself: the system refused every `http://` address, dropped a GET's body and
/// followed redirects.
#[tokio::test]
async fn a_request_written_by_hand_is_sent_as_it_is() {
    let session = session(DIRECT, ["", ""], "hand.example", 80);
    let sender = origin().await;
    session.pool.lock().insert("DIRECT|http|hand.example:80|any".into(), vec![sender]);
    let request = with_body(Request::get("http://hand.example/x").header("x-added", "1").body(()).unwrap(), b"body".to_vec());
    let exchange = session.send_once(request, 1 << 20).await;
    assert_eq!((exchange.status, exchange.error.as_deref()), (Some(200), None));
    let seen = String::from_utf8(exchange.response_body.snapshot().bytes.clone()).unwrap();
    assert_eq!(seen, r#"origin GET /x ["x-added", "host"] body"#);
    assert!(inspected("http://hand.example/").contains("Some(200)"), "listed like any other");

    let failed = session.send_once(get("http://nowhere.example:1/"), 1 << 20).await;
    assert!(failed.status.is_none() && failed.error.is_some());
}

#[tokio::test]
async fn a_websocket_is_relayed_and_its_messages_are_listed() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        let (mut stream, _) = listener.accept().await.unwrap();
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(stream.read_u8().await.unwrap());
        }
        stream.write_all(b"HTTP/1.1 101 Switching Protocols\r\nconnection: upgrade\r\nupgrade: websocket\r\n\r\n").await.unwrap();
        let mut data = [0; 8];
        stream.read_exact(&mut data).await.unwrap();
        stream.write_all(b"\x81\x03yes").await.unwrap();
        let _ = stream.read_u8().await;
    });
    let session = Arc::new(session(DIRECT, ["", ""], "127.0.0.1", port));
    let (client, server) = tokio::io::duplex(16 * 1024);
    tokio::spawn(serve_http(TokioIo::new(server), session, false));
    let (mut sender, connection) = hyper::client::conn::http1::handshake(TokioIo::new(client)).await.unwrap();
    tokio::spawn(connection.with_upgrades());
    let url = format!("http://127.0.0.1:{port}/socket");
    let request = Request::get(&url).header("connection", "upgrade").header("upgrade", "websocket").body(full(vec![])).unwrap();
    let mut stream = TokioIo::new(hyper::upgrade::on(sender.send_request(request).await.unwrap()).await.unwrap());
    // "hi", masked with 1 2 3 4.
    let sent = [0x81, 0x82, 1, 2, 3, 4, b'h' ^ 1, b'i' ^ 2];
    stream.write_all(&sent).await.unwrap();
    let mut answer = [0; 5];
    stream.read_exact(&mut answer).await.unwrap();
    assert_eq!(&answer, b"\x81\x03yes", "relayed as it came");
    let id = crate::conns::recent().into_iter().rev().find(|r| r.url.as_deref() == Some(&url)).unwrap().id;
    let exchange = crate::conns::http(id).unwrap();
    assert_eq!((exchange.request_body.snapshot().bytes, exchange.response_body.snapshot().bytes), (b"hi".to_vec(), b"yes".to_vec()));
    let list = exchange.messages.unwrap().json();
    let sides: Vec<_> = list["list"].as_array().unwrap().iter().map(|m| (m["client"].as_bool().unwrap(), m["size"].as_u64().unwrap())).collect();
    assert_eq!(sides, [(true, 2), (false, 3)]);
}

#[tokio::test]
async fn a_poor_network_slows_and_fails_the_requests_it_is_set_for() {
    let _turn = crate::breakpoint::TURN.lock().await;
    let slow = "http://poor.example/slow";
    // The answer is some 30 bytes: a third of a second at 100 a second.
    crate::conditions::shared().set(br#"{"pattern":"poor.example","latency_ms":200,"down":100}"#).unwrap();
    let started = std::time::Instant::now();
    let [answer, _] = ask(DIRECT, ["", ""], get(slow)).await;
    assert!(answer.contains("origin GET /slow"), "whole and unchanged: {answer}");
    assert!(started.elapsed() > Duration::from_millis(400), "{:?}", started.elapsed());
    // Turned off, what still waits goes at once: 16 KB would take over two minutes.
    let mut body = paced(full(vec![7; 16 << 10]), true);
    let first = body.frame().await.unwrap().unwrap().into_data().unwrap();
    assert_eq!(first.len(), 12, "in parts, not a frame at a time");
    crate::conditions::shared().set(b"null").unwrap();
    let rest = tokio::time::timeout(Duration::from_secs(2), body.collect()).await.expect("no wait is left").unwrap().to_bytes();
    assert_eq!(first.len() + rest.len(), 16 << 10);
    crate::conditions::shared().set(br#"{"pattern":"poor.example","fail_percent":100}"#).unwrap();
    let [answer, inspected] = ask(DIRECT, ["", ""], get(slow)).await;
    assert!(answer.starts_with("error: failed by") && inspected.contains("failed by"), "{answer} {inspected}");
    assert!(ask(DIRECT, ["", ""], get("http://fine.example/")).await[0].starts_with("200"), "others are left alone");
    crate::conditions::shared().set(b"null").unwrap();
}
