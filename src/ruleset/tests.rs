#[tokio::test]
async fn sets_record_their_last_load_hits_and_the_rules_that_use_them() {
    let dir = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-set-status-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(dir.join("ads.list"), "DOMAIN-SUFFIX,ads.example\nDOMAIN,track.example\n").unwrap();
    let text = format!(
        "[Rule]\nRULE-SET,{0},REJECT\nOR,((RULE-SET,{0}),(DOMAIN,x.example)),DIRECT\nRULE-SET,{1},DIRECT\nFINAL,DIRECT\n",
        dir.join("ads.list").display(),
        dir.join("missing.list").display()
    );
    let cfg = crate::config::Config::parse(&text).unwrap();
    let router = crate::router::Router::new(&cfg).unwrap();
    for set in router.rule_sets() {
        let _ = load_on(&set, &dir, Duration::ZERO, None).await;
    }
    let usage = router.rule_set_usage();
    let ads = usage.iter().find(|(s, _)| s[0].source.ends_with("ads.list")).unwrap();
    assert_eq!(
        ads.1.iter().map(|(i, _, p)| (*i, p.as_str())).collect::<Vec<_>>(),
        [(1, "REJECT"), (2, "DIRECT")],
        "the same file is one set used by two rules"
    );
    assert_eq!(ads.0.len(), 2, "each rule keeps its own copy");
    let status = ads.0[0].status.lock().clone();
    assert_eq!((status.entries, status.from.as_deref(), status.error.as_ref()), (2, Some("file"), None));
    assert!(status.updated_at.is_some());
    let missing = usage.iter().find(|(s, _)| s[0].source.ends_with("missing.list")).unwrap();
    assert!(missing.0[0].status.lock().error.as_ref().unwrap().raw.contains("missing.list"));
    let decision = router.decide(&crate::util::Target::new("cdn.ads.example", 443)).await.unwrap();
    assert_eq!(decision.policy, "REJECT");
    let hits = |sets: &[Arc<RuleSet>]| sets.iter().map(|s| s.hits.load(std::sync::atomic::Ordering::Relaxed)).sum::<u64>();
    assert_eq!(hits(&ads.0), 1, "only the rule that decided counts");
    // A route test or trace is not a connection.
    crate::router::preview_route(router.decide(&crate::util::Target::new("cdn.ads.example", 443))).await.unwrap();
    router.trace(&crate::util::Target::new("cdn.ads.example", 443), &crate::rule::ConnInfo::default(), None).await.unwrap();
    assert_eq!(hits(&ads.0), 1, "previews do not count");
    // A reload carries the counts to the new copies.
    let reloaded = crate::router::Router::new(&crate::config::Config::parse(&text).unwrap()).unwrap();
    RuleSet::carry_hits(&reloaded.rule_sets(), &router.rule_sets());
    assert_eq!(hits(&reloaded.rule_sets()), 1);
}

use super::*;

#[test]
fn template_rollouts_admit_a_stable_share_of_installs() {
    let text = |percent: &str| format!("# sluice-template-rollout: {percent}\nproxy-groups: []\nrules: []\n");
    assert!(rollout_admits("proxy-groups: []\n", "any").is_ok(), "no header: everyone");
    let ids: Vec<String> = (0..2000).map(|i| format!("{i:032x}")).collect();
    for (percent, low, high) in [("0", 0, 0), ("20", 300, 500), ("50%", 900, 1100), ("100", 2000, 2000)] {
        let admitted = ids.iter().filter(|id| rollout_admits(&text(percent), id).is_ok()).count();
        assert!((low..=high).contains(&admitted), "{percent}: {admitted}");
    }
    let one = text("30");
    assert_eq!(rollout_admits(&one, "abc").is_ok(), rollout_admits(&one, "abc").is_ok(), "an install keeps its answer");
    let draws: Vec<bool> = (0..40).map(|i| rollout_admits(&format!("{one}# v{i}\n"), "abc").is_ok()).collect();
    assert!(draws.contains(&true) && draws.contains(&false), "a new template draws again");
    assert!(rollout_admits(&text("lots"), "abc").is_err());
}

#[test]
fn templates_are_used_only_when_signed_compatible_and_limited_to_groups_and_rules() {
    use base64::Engine;
    use ring::signature::KeyPair;
    let engine = base64::engine::general_purpose::STANDARD;
    let rng = ring::rand::SystemRandom::new();
    let pkcs8 = ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
    let pair = ring::signature::Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
    let key = engine.encode(pair.public_key().as_ref());
    let sign = |text: &str| engine.encode(pair.sign(text.as_bytes()).as_ref());
    let template = builtin_template("sluice:template/smart-cn").unwrap();
    assert!(template_supports_version(template, "2.1.8").is_err());
    template_supports_version(template, "2.1.9").unwrap();
    verify_template(template, &sign(template), &key).unwrap();
    // Any change after signing, another key, or a template that reaches beyond groups and rules.
    assert!(verify_template(&format!("{template}\n"), &sign(template), &key).is_err());
    let other = engine.encode(
        ring::signature::Ed25519KeyPair::from_pkcs8(ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap().as_ref()).unwrap().public_key().as_ref(),
    );
    assert!(verify_template(template, &sign(template), &other).is_err());
    for extra in [
        "proxies:\n  - {name: X, type: ss, server: a.example, port: 1, cipher: aes-128-gcm, password: x}\n",
        "dns: {nameserver: [1.1.1.1]}\n",
        "proxy-providers: {}\n",
    ] {
        let text = format!("{template}\n{extra}");
        assert!(verify_template(&text, &sign(&text), &key).is_err(), "{extra}");
    }
    let min = template.lines().find(|l| l.starts_with("# sluice-template-min-app:")).unwrap();
    let newer = template.replacen(min, "# sluice-template-min-app: 99.0", 1);
    assert!(verify_template(&newer, &sign(&newer), &key).unwrap_err().to_string().contains("99.0"));
    assert!(verify_template(template, &sign(template), TEMPLATE_KEY).is_err(), "the release key signs real templates only");
}
use std::io::Write;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

#[tokio::test]
async fn startup_download_budget_is_shared_and_failures_schedule_refresh() {
    use std::cell::Cell;
    let polled = Cell::new(false);
    let ((), refresh) = with_startup_cache(async {
        STARTUP_DEADLINE
            .scope(tokio::time::Instant::now() + Duration::from_millis(40), async {
                let result = startup_download(std::future::pending::<Result<()>>()).await;
                assert!(result.unwrap_err().to_string().contains("startup download budget"));
                // Every later source skips network work, rather than getting a new timeout.
                let result = startup_download(async {
                    polled.set(true);
                    Ok(())
                })
                .await;
                assert!(result.is_err());
            })
            .await;
    })
    .await;
    assert!(refresh);
    assert!(!polled.get());
    assert_eq!(startup_download(async { Ok(42) }).await.unwrap(), 42);
    let (_, refresh) = with_startup_cache(startup_download(async { Err::<(), _>(anyhow!("offline")) })).await;
    assert!(refresh, "Cold download errors also need the post-readiness retry");
}

#[tokio::test]
async fn cold_text_and_binary_fetches_defer_and_still_allow_cached_resources() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (_socket, _) = listener.accept().await.unwrap();
        std::future::pending::<()>().await;
    });
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-budget-{}.txt", rand::random::<u64>())));
    let ((), refresh) = with_startup_cache(async {
        STARTUP_DEADLINE
            .scope(tokio::time::Instant::now() + Duration::from_millis(60), async {
                assert!(fetch_cached(&url, Duration::ZERO, None, &cache).await.is_err());
                assert!(!cache.exists(), "Timed-out downloads must not create a cache");
                assert!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, |_| Ok(())).await.is_err());
                // Budget exhaustion must not stop later resources using existing caches.
                std::fs::write(&cache, "cached").unwrap();
                assert_eq!(fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap().text, "cached");
                assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, |b| Ok(b.to_vec())).await.unwrap(), b"cached");
            })
            .await;
    })
    .await;
    server.abort();
    assert!(refresh);
}

/// Each fixture runs exclusively on loopback, with no DNS or external requests.
async fn mock_http(responses: Vec<Vec<u8>>) -> (String, tokio::task::JoinHandle<Vec<String>>) {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let task = tokio::spawn(async move {
        let mut requests = Vec::new();
        for response in responses {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            loop {
                let byte = socket.read_u8().await.unwrap();
                request.push(byte);
                if request.ends_with(b"\r\n\r\n") {
                    break;
                }
            }
            requests.push(String::from_utf8(request).unwrap());
            socket.write_all(&response).await.unwrap();
            socket.shutdown().await.unwrap();
        }
        requests
    });
    (url, task)
}

fn response(status: &str, headers: &str, body: &[u8]) -> Vec<u8> {
    let mut result = format!("HTTP/1.1 {status}\r\n{headers}Connection: close\r\n\r\n").into_bytes();
    result.extend_from_slice(body);
    result
}

/// A signing key for template fixtures, the template-site override and an isolated cache.
use ring::signature::KeyPair as _;
struct TemplateSite {
    key: String,
    pair: ring::signature::Ed25519KeyPair,
    cache: crate::util::TestPath,
}
impl TemplateSite {
    fn new() -> Self {
        use base64::Engine;
        let rng = ring::rand::SystemRandom::new();
        let pkcs8 = ring::signature::Ed25519KeyPair::generate_pkcs8(&rng).unwrap();
        let pair = ring::signature::Ed25519KeyPair::from_pkcs8(pkcs8.as_ref()).unwrap();
        let key = base64::engine::general_purpose::STANDARD.encode(pair.public_key().as_ref());
        let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-templates-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&cache).unwrap();
        TemplateSite { key, pair, cache }
    }
    fn sign(&self, text: &str) -> Vec<u8> {
        use base64::Engine;
        base64::engine::general_purpose::STANDARD.encode(self.pair.sign(text.as_bytes()).as_ref()).into_bytes()
    }
    async fn run<T>(&self, base: &str, future: impl std::future::Future<Output = T>) -> T {
        crate::resource_cache::with_test_directory(self.cache.to_path_buf(), TEST_TEMPLATES.scope((base.to_string(), self.key.clone()), future)).await
    }
}

/// A published template never takes rules back: one older than the built-in copy, or older
/// than the version this install already accepted, is refused even with a valid signature.
#[tokio::test]
async fn an_older_signed_template_never_replaces_a_newer_one() {
    let site = TemplateSite::new();
    let builtin = builtin_template("sluice:template/smart-cn").unwrap();
    let current = template_version(builtin);
    assert!(current > 0, "the built-in template has a version");
    let with = |version: u64, mark: &str| {
        format!("{}# {mark}\n", builtin.replacen(&format!("# sluice-template-version: {current}\n"), &format!("# sluice-template-version: {version}\n"), 1))
    };
    let (older, newer) = (with(current - 1, "older"), with(current + 1, "newer"));
    let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
    let (base, server) = mock_http(vec![
        ok(&site.sign(&older)),
        ok(older.as_bytes()),
        ok(&site.sign(&newer)),
        ok(newer.as_bytes()),
        ok(&site.sign(&older)),
        ok(older.as_bytes()),
    ])
    .await;
    let fetch = || template("sluice:template/smart-cn", Duration::ZERO, &|_: &str| Ok(()));
    site.run(&base, async {
        let first = fetch().await.unwrap();
        assert_eq!((first.from, first.text.as_str()), ("builtin", builtin), "older than the built-in copy");
        let second = fetch().await.unwrap();
        assert_eq!((second.from, second.text.as_str()), ("signed", newer.as_str()));
        let third = fetch().await.unwrap();
        assert_eq!((third.from, third.text.as_str()), ("signed-cache", newer.as_str()), "an old signed copy served again is a rollback");
    })
    .await;
    server.await.unwrap();
}

/// Smart profiles read Sluice's signed GeoSite copy; when the next signature is published
/// but its body cannot be downloaded, the previous copy stays, verified by its own signature.
#[tokio::test]
async fn the_signed_geosite_database_is_verified_and_kept_across_a_failed_update() {
    let site = TemplateSite::new();
    let (a, b) = (b"geosite release A".to_vec(), b"geosite release B".to_vec());
    let sign = |bytes: &[u8]| {
        use base64::Engine;
        base64::engine::general_purpose::STANDARD.encode(site.pair.sign(bytes).as_ref()).into_bytes()
    };
    let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
    let (base, server) = mock_http(vec![
        ok(&sign(&a)),
        ok(&a),
        ok(&sign(&b)),
        response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
        ok(&sign(&b)),
        response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
        ok(&sign(&b)),
        ok(&b),
    ])
    .await;
    let read = || fetch_binary(SLUICE_GEOSITE, Path::new("/"), Duration::ZERO, None, |bytes| Ok(bytes.to_vec()));
    site.run(&base, async {
        assert_eq!(read().await.unwrap(), a);
        assert_eq!(read().await.unwrap(), a, "release B's body failed; A is still verified by its own signature");
        assert_eq!(read().await.unwrap(), a, "and again: B's signature was never recorded as A's");
        assert_eq!(read().await.unwrap(), b);
    })
    .await;
    let requests = server.await.unwrap();
    assert!(requests.iter().all(|r| r.starts_with("GET /geosite.dat")), "{requests:?}");
}

#[test]
fn a_file_in_a_privacy_protected_folder_says_why_it_cannot_be_read() {
    for path in [
        "/Users/a/Desktop/sub.yaml",
        "/Users/a/Documents/x/sub.yaml",
        "/Users/a/Downloads/s.txt",
        "/Users/a/Library/Mobile Documents/com~apple~CloudDocs/s.yaml",
    ] {
        assert!(protected_folder(Path::new(path)).is_some(), "{path}");
        let error = read_failure(std::io::Error::from(std::io::ErrorKind::PermissionDenied), Path::new(path));
        assert_eq!(crate::problem::classify(&error).0, Code::FileProtected, "{path}");
    }
    for path in ["/Users/a/Sluice/sub.yaml", "/Users/a/Library/Application Support/Sluice/sub.yaml", "/tmp/Desktop/sub.yaml", "/Users/a/Desktop"] {
        assert!(protected_folder(Path::new(path)).is_none(), "{path}");
    }
}

#[test]
fn template_headers_give_the_version_and_renamed_groups() {
    let text = "# sluice-template-version: 42\n# sluice-template-renames: Telegram=社交, 社交媒体 = 社交, bad, Same=Same\nrules: []\n";
    assert_eq!(template_version(text), 42);
    assert_eq!(template_version("rules: []\n"), 0);
    assert_eq!(template_renames(text), [("Telegram".to_string(), "社交".to_string()), ("社交媒体".to_string(), "社交".to_string())]);
    assert!(template_renames(builtin_template("sluice:template/smart-global").unwrap()).contains(&("Telegram".into(), "社交".into())));
}

/// The website's signature already belongs to the next template, whose body this
/// install cannot take (its rollout excludes it, or the download fails). The previous signed
/// copy stays in use, verified by the signature it was accepted with.
#[tokio::test]
async fn a_new_signature_never_invalidates_the_previous_signed_template() {
    let site = TemplateSite::new();
    let builtin = builtin_template("sluice:template/smart-cn").unwrap();
    let a = format!("{builtin}\n# fixture A\n");
    let b = format!("{builtin}\n# sluice-template-rollout: 0\n# fixture B\n");
    let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
    let (base, server) = mock_http(vec![
        ok(&site.sign(&a)),
        ok(a.as_bytes()),
        ok(&site.sign(&b)),
        ok(b.as_bytes()),
        ok(&site.sign(&b)),
        response("500 Internal Server Error", "Content-Length: 0\r\n", b""),
    ])
    .await;
    let fetch = || template("sluice:template/smart-cn", Duration::ZERO, &|_: &str| Ok(()));
    site.run(&base, async {
        let first = fetch().await.unwrap();
        assert_eq!((first.from, first.text.as_str()), ("signed", a.as_str()));
        // B is signed and published, but this install is outside its rollout.
        let kept = fetch().await.unwrap();
        assert_eq!((kept.from, kept.text.as_str()), ("signed-cache", a.as_str()), "{:?}", kept.last_error);
        // B's body cannot be downloaded.
        let kept = fetch().await.unwrap();
        assert_eq!((kept.from, kept.text.as_str()), ("signed-cache", a.as_str()), "{:?}", kept.last_error);
    })
    .await;
    let requests = server.await.unwrap();
    assert_eq!(requests.iter().filter(|r| r.starts_with("GET /smart-cn.yaml.sig ")).count(), 3);
}

/// A first start uses the built-in template without asking the website; the first
/// scheduled update downloads the signed one, with no manual update needed.
#[tokio::test]
async fn a_scheduled_refresh_makes_the_first_template_download() {
    let site = TemplateSite::new();
    let builtin = builtin_template("sluice:template/smart-cn").unwrap();
    let published = format!("{builtin}\n# fixture published\n");
    let ok = |body: &[u8]| response("200 OK", &format!("Content-Length: {}\r\n", body.len()), body);
    let (base, server) = mock_http(vec![ok(&site.sign(&published)), ok(published.as_bytes())]).await;
    let interval = Duration::from_secs(86400);
    site.run(&base, async {
        let startup = template("sluice:template/smart-cn", interval, &|_: &str| Ok(())).await.unwrap();
        assert_eq!(startup.from, "builtin", "a first start never waits on the network");
        let scheduled = as_scheduled_refresh(template("sluice:template/smart-cn", interval, &|_: &str| Ok(()))).await.unwrap();
        assert_eq!((scheduled.from, scheduled.text.as_str()), ("signed", published.as_str()));
        // From then on the downloaded copy is used, fresh within the interval.
        let cached = template("sluice:template/smart-cn", interval, &|_: &str| Ok(())).await.unwrap();
        assert_eq!(cached.text, published);
    })
    .await;
    let requests = server.await.unwrap();
    assert_eq!(requests.len(), 2, "only the scheduled refresh asked the website: {requests:?}");
}

#[test]
fn subscription_userinfo_headers() {
    let meta = FetchMetadata::from_headers(Some(" upload = 12 ; download=34; total = 1000 ; expire=1800000000; unknown=1"), Some(" 24 "));
    assert_eq!((meta.upload, meta.download, meta.total, meta.expire, meta.update_interval_hours), (Some(12), Some(34), Some(1000), Some(1800000000), Some(24)));
    let partial = FetchMetadata::from_headers(Some("download=0; upload=invalid; total=-1; broken"), Some("invalid"));
    assert_eq!(partial, FetchMetadata { download: Some(0), ..Default::default() });
    assert_eq!(FetchMetadata::from_headers(None, None), FetchMetadata::default());
}

#[tokio::test]
async fn download_proxy_tunnels_domain_without_local_dns_and_keeps_request_metadata() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let proxy = listener.local_addr().unwrap();
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut head = Vec::new();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(socket.read_u8().await.unwrap());
        }
        assert!(head.starts_with(b"CONNECT download.invalid:80 HTTP/1.1\r\n"));
        socket.write_all(b"HTTP/1.1 200 Connection established\r\n\r\n").await.unwrap();
        head.clear();
        while !head.ends_with(b"\r\n\r\n") {
            head.push(socket.read_u8().await.unwrap());
        }
        assert!(head.starts_with(b"GET /subscription?type=yaml HTTP/1.1\r\n"));
        assert!(String::from_utf8(head).unwrap().contains("User-Agent: Fixture/1\r\n"));
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nSubscription-Userinfo: total=100\r\n\r\nnodes").await.unwrap();
    });
    let (status, headers, body) =
        http_exchange(&url::Url::parse("http://download.invalid/subscription?type=yaml").unwrap(), "Fixture/1", 0, Some(proxy), None).await.unwrap();
    assert_eq!(status, 200);
    assert_eq!(headers["subscription-userinfo"], "total=100");
    assert_eq!(body, "nodes");
    server.await.unwrap();
    assert!(parse_download_proxy("192.168.1.1:8080").is_err());
    assert!(parse_download_proxy("127.0.0.1:0").is_err());
    assert!(parse_download_proxy("127.0.0.1:6252").is_ok());
}

#[tokio::test]
async fn interrupted_download_retries_with_a_fresh_connection() {
    let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        for first in [true, false] {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut head = Vec::new();
            while !head.ends_with(b"\r\n\r\n") {
                head.push(socket.read_u8().await.unwrap());
            }
            if first {
                socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial").await.unwrap();
            } else {
                socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nnodes").await.unwrap();
            }
        }
    });
    assert_eq!(http_get(&url, None).await.unwrap().text, "nodes");
    server.await.unwrap();
    assert!(!retryable_download(&anyhow!("HTTP 403: Forbidden")));
    assert!(!retryable_download(&anyhow!("bad certificate")));
}

#[tokio::test]
async fn invalid_rule_downloads_keep_good_cache_and_allow_explicit_empty_or_partial_lists() {
    for (kind, good, partial) in [
        (SetKind::Domains, "cached.example\n", "new.example\n<html>bad</html>\n"),
        (SetKind::Rules, "DOMAIN,cached.example\n", "DOMAIN,new.example\nUNSUPPORTED,value\n"),
    ] {
        let (url, server) = mock_http(vec![
            response("200 OK", "", b"<html>Login required</html>"),
            response("200 OK", "", partial.as_bytes()),
            response("200 OK", "", b"# empty on purpose\npayload:\n"),
        ])
        .await;
        let cache = cache_path(&url, None);
        std::fs::create_dir_all(cache.parent().unwrap()).unwrap();
        std::fs::write(&cache, good).unwrap();
        let set = RuleSet::new(&url, kind);
        assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 1);
        assert!(set.data.read().match_domain("cached.example"));
        assert_eq!(std::fs::read_to_string(&cache).unwrap(), good);
        assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 1);
        assert!(set.data.read().match_domain("new.example"));
        assert_eq!(load(&set, Path::new("."), Duration::ZERO).await.unwrap(), 0);
        assert!(set.data.read().is_empty());
        server.await.unwrap();
        std::fs::remove_file(cache.with_extension("meta.json")).unwrap();
        std::fs::remove_file(cache).unwrap();
    }
}

#[tokio::test]
async fn startup_uses_expired_text_without_contacting_server_and_refresh_keeps_normal_policy() {
    let (url, server) = mock_http(vec![response("200 OK", "Subscription-Userinfo: total=200\r\n", b"new nodes")]).await;
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-startup-{}.txt", rand::random::<u64>())));
    std::fs::write(&cache, "cached nodes").unwrap();
    let sidecar = cache.with_extension("meta.json");
    std::fs::write(&sidecar, br#"{"total":100,"last_fetch":1}"#).unwrap();
    let (result, refresh) =
        tokio::time::timeout(Duration::from_millis(200), with_startup_cache(fetch_cached(&url, Duration::ZERO, None, &cache))).await.unwrap();
    let result = result.unwrap();
    assert_eq!(result.text, "cached nodes");
    assert_eq!(result.from, "startup cache");
    assert_eq!(result.metadata.total, Some(100));
    assert_eq!(result.metadata.last_fetch, Some(1));
    assert!(result.last_error.is_none(), "An old cache is not a failed update");
    assert!(refresh);
    assert!(!server.is_finished());
    let fresh = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
    assert_eq!(fresh.text, "new nodes");
    assert_eq!(fresh.metadata.total, Some(200));
    assert_eq!(server.await.unwrap().len(), 1, "Only the refresh may contact the server");
    std::fs::remove_file(cache).unwrap();
    std::fs::remove_file(sidecar).unwrap();
}

#[tokio::test]
async fn startup_downloads_missing_cache_but_does_not_refresh_fresh_cache_again() {
    let (url, server) = mock_http(vec![response("200 OK", "", b"first nodes")]).await;
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-startup-miss-{}.txt", rand::random::<u64>())));
    let (result, refresh) = with_startup_cache(fetch_cached(&url, Duration::from_secs(3600), None, &cache)).await;
    assert_eq!(result.unwrap().text, "first nodes");
    assert!(!refresh);
    server.await.unwrap();
    let (result, refresh) = with_startup_cache(fetch_cached(&url, Duration::from_secs(3600), None, &cache)).await;
    assert_eq!(result.unwrap().from, "cache");
    assert!(!refresh);
    std::fs::remove_file(cache.with_extension("meta.json")).unwrap();
    std::fs::remove_file(cache).unwrap();
}

#[tokio::test]
async fn startup_reuses_only_valid_binary_cache() {
    let bytes = crate::geosite::tests::fixture();
    let (url, server) = mock_http(vec![response("200 OK", "", &bytes)]).await;
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-startup-binary-{}.dat", rand::random::<u64>())));
    std::fs::write(&cache, &bytes).unwrap();
    let parse = |b: &[u8]| crate::geosite::parse(b, "category-ads-all");
    let (result, refresh) = with_startup_cache(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
    assert_eq!(result.unwrap().len(), 4);
    assert!(refresh);
    assert!(!server.is_finished());
    std::fs::write(&cache, b"corrupt database").unwrap();
    let (result, refresh) = with_startup_cache(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
    assert_eq!(result.unwrap().len(), 4);
    assert!(!refresh, "A corrupt cache must be replaced through the normal download path");
    server.await.unwrap();
    assert_eq!(std::fs::read(&cache).unwrap(), bytes);
    std::fs::remove_file(cache).unwrap();
}

#[tokio::test]
async fn cached_download_does_not_multiply_the_retry_limit() {
    let truncated = response("200 OK", "Content-Length: 100\r\n", b"partial");
    let (url, server) = mock_http(vec![truncated.clone(), truncated.clone(), truncated, response("200 OK", "", b"fourth")]).await;
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-retry-{}.txt", rand::random::<u64>())));
    let result = fetch_cached(&url, Duration::ZERO, None, &cache).await;
    server.abort();
    let _ = server.await;
    let _ = std::fs::remove_file(cache);
    assert!(result.is_err(), "the cache layer must not start another set of retries");
}

#[test]
fn compressed_bodies_decode_offline() {
    let original = "HK = trojan, h, 443, password=p\n禁止访问".as_bytes();
    let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    gzip.write_all(original).unwrap();
    let gzip = gzip.finish().unwrap();
    assert_eq!(decode_body(gzip, Some("gzip")).unwrap(), original);
    let mut zlib = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
    zlib.write_all(original).unwrap();
    assert_eq!(decode_body(zlib.finish().unwrap(), Some("deflate")).unwrap(), original);
    let mut raw = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
    raw.write_all(original).unwrap();
    assert_eq!(decode_body(raw.finish().unwrap(), Some("deflate")).unwrap(), original);
    assert!(decode_body(b"truncated".to_vec(), Some("gzip")).is_err());
}

#[tokio::test]
async fn binary_database_cache_preserves_bytes_and_rejects_invalid_updates() {
    let bytes = crate::geosite::tests::fixture();
    let replies = vec![response("200 OK", "", &bytes), response("200 OK", "", b"<html>not a database</html>")];
    let (url, server) = mock_http(replies).await;
    let cache = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-geosite-{}.dat", rand::random::<u64>())));
    let parse = |b: &[u8]| crate::geosite::parse(b, "category-ads-all");
    assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse).await.unwrap().len(), 4);
    assert_eq!(std::fs::read(&cache).unwrap(), bytes);
    // A fresh category view is read without a second network request.
    let (fresh, failed) = with_refresh_status(fetch_binary_cached(&url, Duration::from_secs(3600), &cache, None, parse)).await;
    assert_eq!(fresh.unwrap().len(), 4);
    assert!(!failed);
    // HTTP 200 with corrupt data must leave the previous valid cache intact.
    let (fallback, failed) = with_refresh_status(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse)).await;
    assert_eq!(fallback.unwrap().len(), 4);
    assert!(failed, "A valid stale fallback must still schedule a deferred retry");
    assert_eq!(std::fs::read(&cache).unwrap(), bytes);
    server.await.unwrap();
    // Offline refresh still uses the valid database, including non-UTF-8 fields.
    assert_eq!(fetch_binary_cached(&url, Duration::ZERO, &cache, None, parse).await.unwrap().len(), 4);
    std::fs::remove_file(cache).unwrap();
}

#[tokio::test]
async fn geosite_loads_relative_binary_file_and_retains_live_data_on_error() {
    let root = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-geosite-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&root).unwrap();
    let path = root.join("fixture.dat");
    std::fs::write(&path, crate::geosite::tests::fixture()).unwrap();
    let set = RuleSet::geosite("category-ads-all", "fixture.dat");
    assert_eq!(load(&set, &root, Duration::ZERO).await.unwrap(), 4);
    assert!(set.data.read().match_domain("sub.ads.example"));
    std::fs::write(&path, b"bad database").unwrap();
    assert!(load(&set, &root, Duration::ZERO).await.is_err());
    assert!(set.data.read().match_domain("sub.ads.example"));
    std::fs::remove_dir_all(root).unwrap();
}

#[test]
fn external_lists_report_unloadable_nested_geosite_rules() {
    let (data, skipped) = SetData::parse("GEOSITE,ads\nNOT,((GEOSITE,ads))\nDOMAIN,ads.example", SetKind::Rules);
    assert_eq!(skipped, 2);
    assert_eq!(data.len(), 1);
    assert!(data.match_domain("ads.example"));
}

#[tokio::test]
async fn http_redirects_gzip_chunked_and_default_agent() {
    let mut gzip = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::default());
    gzip.write_all("HK = trojan, localhost, 443, password=p\n".as_bytes()).unwrap();
    let gzip = gzip.finish().unwrap();
    let mut chunked = Vec::new();
    for chunk in gzip.chunks(7) {
        chunked.extend_from_slice(format!("{:x};extension=yes\r\n", chunk.len()).as_bytes());
        chunked.extend_from_slice(chunk);
        chunked.extend_from_slice(b"\r\n");
    }
    chunked.extend_from_slice(b"0\r\nX-Trailer: yes\r\n\r\n");
    let (destination, final_server) = mock_http(vec![response("200 OK", "Transfer-Encoding: chunked\r\nContent-Encoding: gzip\r\nSubscription-Userinfo: upload=1; download=2; total=3; expire=4\r\nProfile-Update-Interval: 12\r\n", &chunked)]).await;
    let (origin, redirects) = mock_http(vec![
        response("302 Found", "Location: ../next?token=1\r\n", b""),
        response("307 Temporary Redirect", &format!("Location: {destination}/final\r\n"), b""),
    ])
    .await;
    let result = http_get(&format!("{origin}/dir/start"), None).await.unwrap();
    assert!(result.text.starts_with("HK = trojan"));
    assert_eq!(result.metadata.total, Some(3));
    assert_eq!(result.metadata.update_interval_hours, Some(12));
    assert!(result.metadata.last_fetch.is_some());
    let requests = redirects.await.unwrap();
    assert!(requests[0].starts_with("GET /dir/start HTTP/1.1"));
    assert!(requests[1].starts_with("GET /next?token=1 HTTP/1.1"));
    for request in requests.into_iter().chain(final_server.await.unwrap()) {
        assert!(request.contains(&format!("User-Agent: {DEFAULT_USER_AGENT}\r\n")));
        assert!(request.contains("Accept-Encoding: gzip\r\n"));
    }
}

#[tokio::test]
async fn http_complete_bodies_do_not_wait_for_connection_close() {
    for chunked in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let url = format!("http://{}", listener.local_addr().unwrap());
        let (release, keep_open) = tokio::sync::oneshot::channel::<()>();
        let server = tokio::spawn(async move {
            let (mut socket, _) = listener.accept().await.unwrap();
            let mut request = Vec::new();
            while !request.ends_with(b"\r\n\r\n") {
                request.push(socket.read_u8().await.unwrap());
            }
            let response = if chunked {
                b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5;ext=yes\r\nhello\r\n0\r\nX-Trailer: done\r\n\r\n".as_slice()
            } else {
                b"HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello".as_slice()
            };
            for fragment in response.chunks(7) {
                socket.write_all(fragment).await.unwrap();
            }
            let _ = keep_open.await;
        });
        let result = tokio::time::timeout(Duration::from_secs(1), http_get(&url, None)).await;
        let _ = release.send(());
        server.await.unwrap();
        assert_eq!(result.expect("complete HTTP body must not wait for EOF").unwrap().text, "hello");
    }
}

#[tokio::test]
async fn http_rejects_truncated_or_oversized_bodies() {
    for (headers, body) in [
        ("Content-Length: 5\r\n".to_string(), b"hi".as_slice()),
        ("Transfer-Encoding: chunked\r\n".to_string(), b"5\r\nhi".as_slice()),
        (format!("Content-Length: {}\r\n", MAX_BODY + 1), b"".as_slice()),
        ("Transfer-Encoding: chunked\r\n".to_string(), b"ffffffffffffffff\r\n".as_slice()),
    ] {
        let (url, server) = mock_http(vec![response("200 OK", &headers, body)]).await;
        assert!(http_get(&url, None).await.is_err());
        server.await.unwrap();
    }
}

#[tokio::test]
async fn http_deflate_custom_agent_and_2xx() {
    for raw in [false, true] {
        let body = if raw {
            let mut encoder = flate2::write::DeflateEncoder::new(Vec::new(), flate2::Compression::default());
            encoder.write_all(b"nodes").unwrap();
            encoder.finish().unwrap()
        } else {
            let mut encoder = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::default());
            encoder.write_all(b"nodes").unwrap();
            encoder.finish().unwrap()
        };
        let (url, server) = mock_http(vec![response("201 Created", &format!("Content-Encoding: deflate\r\nContent-Length: {}\r\n", body.len()), &body)]).await;
        assert_eq!(http_get(&url, Some("Other/5.0")).await.unwrap().text, "nodes");
        assert!(server.await.unwrap()[0].contains("User-Agent: Other/5.0\r\n"));
    }
}

#[tokio::test]
async fn http_errors_include_status_and_bounded_lossy_body() {
    let mut body = "禁止访问".as_bytes().to_vec();
    body.push(0xff);
    body.extend_from_slice(&[b'x'; 300]);
    let (url, server) = mock_http(vec![response("403 Forbidden", "", &body)]).await;
    let error = http_get(&url, None).await.err().unwrap().to_string();
    assert!(error.starts_with("HTTP 403: 禁止访问�"));
    assert!(error.len() < 230);
    server.await.unwrap();
}

#[tokio::test]
async fn http_redirect_limit_allows_five_hops() {
    let redirect = response("302 Found", "Location: /again\r\n", b"");
    let mut responses = vec![redirect.clone(); 5];
    responses.push(response("200 OK", "", b"ok"));
    let (url, server) = mock_http(responses).await;
    assert_eq!(http_get(&url, None).await.unwrap().text, "ok");
    assert_eq!(server.await.unwrap().len(), 6);
    let (url, server) = mock_http(vec![redirect; 6]).await;
    assert!(http_get(&url, None).await.err().unwrap().to_string().contains("too many redirects"));
    server.await.unwrap();
}

#[tokio::test]
async fn cached_metadata_survives_reload_and_stale_fallback() {
    let (url, server) = mock_http(vec![
        response("200 OK", "Subscription-Userinfo: download=8; total=100\r\nProfile-Update-Interval: 6\r\n", b"nodes"),
        response("403 Forbidden", "", "禁止访问".as_bytes()),
    ])
    .await;
    let dir =
        crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-sub-cache-{}-{}", std::process::id(), url.rsplit(':').next().unwrap())));
    let cache = dir.join("body.txt");
    let first = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
    let cached = fetch_cached(&url, Duration::from_secs(3600), None, &cache).await.unwrap();
    assert_eq!(cached.from, "cache");
    assert_eq!(cached.metadata, first.metadata);
    let stale = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
    assert_eq!(stale.from, "stale cache");
    assert_eq!(stale.text, "nodes");
    assert_eq!(stale.metadata, first.metadata);
    assert!(stale.last_error.unwrap().raw.contains("HTTP 403: 禁止访问"));
    server.await.unwrap();
    std::fs::remove_dir_all(dir).unwrap();
    assert_ne!(cache_path(&url, None), cache_path(&url, Some("custom")));
}

#[tokio::test]
async fn a_download_the_network_kept_from_running_keeps_the_cache_without_counting_as_a_failure() {
    let (url, server) = mock_http(vec![response("200 OK", "", b"nodes")]).await;
    let dir =
        crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-net-wait-{}-{}", std::process::id(), url.rsplit(':').next().unwrap())));
    let cache = dir.join("body.txt");
    fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
    server.await.unwrap();
    // The server is gone now; the network "has not come back".
    let (waiting, failed) = with_refresh_status(crate::netstate::with_network_down(fetch_cached(&url, Duration::ZERO, None, &cache))).await;
    let waiting = waiting.unwrap();
    assert_eq!((waiting.from, waiting.text.as_str()), ("cache", "nodes"));
    assert!(waiting.last_error.is_none(), "no failed update while the network is down");
    assert!(failed, "the download is still retried once the network works");
    // An update the user asked for says why it did not happen.
    let asked = as_requested(crate::netstate::with_network_down(fetch_cached(&url, Duration::ZERO, None, &cache))).await.unwrap();
    assert_eq!(asked.from, "stale cache");
    assert_eq!(asked.last_error.unwrap().code, Code::NetworkNotReady);
    // With the network up, the same failure is the server's.
    let stale = fetch_cached(&url, Duration::ZERO, None, &cache).await.unwrap();
    assert_eq!(stale.from, "stale cache");
    assert_ne!(stale.last_error.unwrap().code, Code::NetworkNotReady);
}

#[tokio::test]
async fn a_slow_download_that_keeps_sending_is_not_a_timeout() {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let url = format!("http://{}/slow", listener.local_addr().unwrap());
    let server = tokio::spawn(async move {
        let (mut socket, _) = listener.accept().await.unwrap();
        let mut request = [0u8; 1024];
        let _ = socket.read(&mut request).await.unwrap();
        socket.write_all(b"HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n").await.unwrap();
        for byte in b"slow" {
            tokio::time::sleep(Duration::from_millis(300)).await;
            socket.write_all(&[*byte]).await.unwrap();
        }
    });
    let got = tokio::time::timeout(Duration::from_secs(10), http_get(&url, None)).await.unwrap().unwrap();
    assert_eq!(got.text, "slow");
    server.await.unwrap();
}

#[test]
fn rule_list() {
    let text = "# comment\nDOMAIN,exact.com\nDOMAIN-SUFFIX,google.com\nDOMAIN-KEYWORD,ads\nIP-CIDR,10.0.0.0/8,no-resolve\nUSER-AGENT,foo*\n";
    let (d, skipped) = SetData::parse(text, SetKind::Rules);
    assert_eq!((d.len(), skipped), (4, 1));
    assert!(d.match_domain("exact.com") && !d.match_domain("a.exact.com"));
    assert!(d.match_domain("google.com") && d.match_domain("mail.google.com") && !d.match_domain("notgoogle.com"));
    assert!(d.match_domain("x.ads.net"));
    // A line's own no-resolve keeps it a matcher (see `a_cidr_line_keeps_its_own_no_resolve`);
    // the router checks those next to the fast range list.
    assert!(matches!(d.others()[0], Matcher::IpCidr { no_resolve: true, .. }));
    let (plain, _) = SetData::parse("IP-CIDR,10.0.0.0/8\n", SetKind::Rules);
    assert!(plain.match_ip("10.2.3.4".parse().unwrap()) && !plain.match_ip("11.0.0.1".parse().unwrap()));
}

#[tokio::test]
async fn file_url_rule_set_uses_shared_fetcher() {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/fixtures/local-check/rules.list");
    let source = url::Url::from_file_path(path).unwrap();
    let set = RuleSet::new(source.as_str(), SetKind::Rules);
    assert!(load(&set, Path::new("/unused"), Duration::ZERO).await.unwrap() > 0);
    assert!(set.data.read().match_domain("set.test"));
    assert!(fetch("file://remote.example/rules.list", Path::new("."), Duration::ZERO, None).await.is_err());
}

#[tokio::test]
async fn a_reload_that_cannot_read_a_set_keeps_the_running_entries() {
    let dir = crate::util::TestPath::new(crate::util::test_temp_dir().join(format!("sluice-keep-set-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let file = dir.join("private.list");
    std::fs::write(&file, "DOMAIN-SUFFIX,private.test\n").unwrap();
    let source = url::Url::from_file_path(&file).unwrap();
    let running = RuleSet::new(source.as_str(), SetKind::Rules);
    load(&running, &dir, Duration::ZERO).await.unwrap();
    std::fs::remove_file(&file).unwrap();
    let rebuilt = RuleSet::new(source.as_str(), SetKind::Rules);
    assert!(load(&rebuilt, &dir, Duration::ZERO).await.is_err());
    assert!(!rebuilt.data.read().match_domain("a.private.test"));
    assert!(rebuilt.keep_previous_on_failure(std::slice::from_ref(&running)));
    assert!(rebuilt.data.read().match_domain("a.private.test"), "matches what the running set had");
    assert!(rebuilt.status.lock().error.is_some(), "the failure is still reported");
    // A different source is never borrowed from.
    let other = RuleSet::new("file:///elsewhere.list", SetKind::Rules);
    other.record(&Err(anyhow!("missing")));
    assert!(!other.keep_previous_on_failure(&[running]));
}

#[test]
fn a_cidr_line_keeps_its_own_no_resolve() {
    let (d, skipped) = SetData::parse("IP-CIDR,0.0.0.0/0,no-resolve\nIP-CIDR,10.0.0.0/8\n", SetKind::Rules);
    assert_eq!((d.len(), skipped), (2, 0));
    assert_eq!(d.cidr.len(), 1, "the plain line stays in the fast list");
    assert!(matches!(d.others()[0], Matcher::IpCidr { no_resolve: true, .. }));
}

#[test]
fn extended_types_in_rule_list() {
    let text = "PROCESS-NAME,curl\nDST-PORT,22\nAND,((DOMAIN,a.com),(PROTOCOL,UDP))\nURL-REGEX,^http://x\nBOGUS,1\n";
    let (d, skipped) = SetData::parse(text, SetKind::Rules);
    assert_eq!((d.len(), skipped), (4, 1));
    assert!(matches!(d.others()[0], Matcher::ProcessName(ref n) if n == "curl"));
    assert!(matches!(d.others()[2], Matcher::And(_)));
}

#[test]
fn domain_list_and_yaml_payload() {
    let (d, _) = SetData::parse("apple.com\n.icloud.com\n", SetKind::Domains);
    assert!(d.match_domain("apple.com") && !d.match_domain("www.apple.com"));
    assert!(d.match_domain("icloud.com") && d.match_domain("p1.icloud.com"));
    let (d, _) = SetData::parse("payload:\n  - '+.github.com'\n  - 'raw.example.org'\n", SetKind::Domains);
    assert!(d.match_domain("api.github.com") && d.match_domain("raw.example.org"));
}

#[test]
fn notes_quotes_and_single_addresses_in_a_list() {
    let text = "DOMAIN,a.test // note\nDOMAIN-SUFFIX,b.test # note\nIP-CIDR,8.8.8.8 ; note\nURL-REGEX,\"^http://c\\.test/(x|y),z\"\n  - 'DOMAIN,d.test'\nDEVICE-NAME,Kids\n";
    let (d, skipped) = SetData::parse(text, SetKind::Rules);
    assert_eq!(skipped, 1);
    for name in ["a.test", "x.b.test", "d.test"] {
        assert!(d.match_domain(name), "{name}");
    }
    assert!(d.match_ip("8.8.8.8".parse().unwrap()) && !d.match_ip("8.8.8.9".parse().unwrap()));
    assert!(matches!(d.others()[0], Matcher::UrlRegex(ref re) if re.is_match("http://c.test/x,z")));
    let (d, skipped) = SetData::parse(".e.test # ads\nf.test\n", SetKind::Domains);
    assert!(skipped == 0 && d.match_domain("x.e.test") && d.match_domain("f.test"));
}

#[tokio::test]
async fn lan_and_system_are_built_in_unless_a_file_has_the_name() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-builtin-set-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let load_set = |name: &'static str| {
        let dir = dir.to_path_buf();
        async move {
            let set = RuleSet::new(name, SetKind::Rules);
            load(&set, &dir, Duration::ZERO).await.unwrap();
            set
        }
    };
    let lan = load_set("LAN").await;
    assert!(lan.data.read().match_ip("192.168.1.9".parse().unwrap()) && lan.data.read().match_ip("fe80::1".parse().unwrap()));
    assert!(lan.data.read().match_domain("printer.local") && !lan.data.read().match_ip("8.8.8.8".parse().unwrap()));
    assert_eq!((lan.data.read().skipped, lan.is_remote()), (0, false));
    let system = load_set("SYSTEM").await;
    assert!(system.data.read().match_domain("1-courier.push.apple.com") && system.data.read().skipped == 0);
    std::fs::write(dir.join("LAN"), "DOMAIN,own.test\n").unwrap();
    let own = load_set("LAN").await;
    assert!(own.data.read().match_domain("own.test") && !own.data.read().match_domain("printer.local"));
}
