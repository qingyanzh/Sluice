use super::*;

const PROFILE: &str = "[Script]
job = type=cron, cronexp=\"0 0 1 1 *\", script-path=job.js
[Proxy]
A = trojan, a.example, 443, password=x
[Proxy Group]
G = select, A, DIRECT
Auto = url-test, A, DIRECT, url=http://127.0.0.1:9/, tolerance=50
[Egress Guard]
service = domains=guarded.example, expect-ip=203.0.113.0/24
[Rule]
DOMAIN,one.example,G
FINAL,DIRECT
";

/// Every endpoint with its status, and its error when it has one, but for those that reach the
/// network, end the process, write a file or clear what other tests share.
const REQUESTS: &[(&str, &str, &str)] = &[
    ("GET /v1/ip-info?family=5", "400 Bad Request", "IP family must be 4 or 6"),
    ("GET /v1/guard", "200 OK", ""),
    ("POST /v1/guard/suspects/dismiss", "400 Bad Request", "key is required"),
    ("POST /v1/guard/suspects/dismiss?key=k", "200 OK", ""),
    ("POST /v1/guard/exits", "400 Bad Request", "policy is required"),
    ("POST /v1/guard/exits?policy=DIRECT", "200 OK", ""),
    ("POST /v1/guard/check?name=none", "404 Not Found", "unknown guard"),
    ("HEAD /v1/status", "200 OK", ""),
    ("GET /v1/status", "200 OK", ""),
    ("POST /v1/subscriptions/update?name=none", "400 Bad Request", "read /nowhere/unused.conf: No such file or directory (os error 2)"),
    ("GET /v1/problems", "200 OK", ""),
    ("GET /v1/rules", "200 OK", ""),
    ("GET /v1/rulesets", "200 OK", ""),
    ("POST /v1/rulesets/update", "200 OK", ""),
    ("POST /v1/scripts/job/enabled?enabled=maybe", "400 Bad Request", "enabled must be true or false"),
    ("POST /v1/scripts/job/enabled", "400 Bad Request", "enabled must be true or false"),
    ("POST /v1/scripts/none/enabled?enabled=true", "404 Not Found", "script not found"),
    ("POST /v1/scripts/job/enabled?enabled=false", "200 OK", ""),
    ("POST /v1/scripts/job/run", "409 Conflict", "script disabled"),
    ("POST /v1/scripts/none/run", "404 Not Found", "cron script not found"),
    ("POST /v1/scripts/run", "404 Not Found", "not found"),
    ("GET /v1/scripts/notifications", "200 OK", ""),
    ("GET /v1/scripts", "200 OK", ""),
    ("GET /v1/modules", "200 OK", ""),
    ("GET /v1/subscriptions", "200 OK", ""),
    ("GET /v1/policies", "200 OK", ""),
    ("POST /v1/policies/none/test", "404 Not Found", r#"no such group "none""#),
    ("POST /v1/policies//test", "404 Not Found", r#"no such group """#),
    ("GET /v1/nodes/history?node=none", "200 OK", ""),
    ("POST /v1/nodes/none/test?url=http://127.0.0.1:9/", "404 Not Found", r#"no such node or group "none""#),
    ("POST /v1/nodes//test", "404 Not Found", "not found"),
    ("POST /v1/policies/G", "400 Bad Request", "missing ?select="),
    ("POST /v1/policies/G?select=none", "400 Bad Request", r#""none" is not an option of group "G""#),
    ("PUT /v1/policies/G?select=DIRECT", "400 Bad Request", "persist selections /nowhere/unused.conf.selections.json"),
    ("GET /v1/global", "200 OK", ""),
    ("POST /v1/global", "400 Bad Request", "missing ?select="),
    ("PUT /v1/global?select=none", "400 Bad Request", r#"unknown global outbound "none""#),
    ("POST /v1/global?select=G", "400 Bad Request", r#"unknown global outbound "G""#),
    ("GET /v1/mode", "200 OK", ""),
    ("POST /v1/mode?set=sideways", "400 Bad Request", "set= must be rule, direct or global"),
    ("PUT /v1/mode?set=rule", "200 OK", ""),
    ("GET /v1/traffic", "200 OK", ""),
    ("GET /v1/dns/privacy", "200 OK", ""),
    ("GET /v1/dns", "200 OK", ""),
    ("POST /v1/modules/update", "400 Bad Request", "name is required"),
    ("POST /v1/modules/update?name=none", "400 Bad Request", "No such file or directory (os error 2)"),
    ("POST /v1/reload", "400 Bad Request", "read /nowhere/unused.conf: No such file or directory (os error 2)"),
    ("GET /v1/connections", "200 OK", ""),
    ("GET /v1/connections/active", "200 OK", ""),
    ("GET /v1/connections/18446744073709551615/http", "404 Not Found", "no HTTP details for this connection"),
    ("GET /v1/connections//http", "404 Not Found", "not found"),
    ("DELETE /v1/connections/18446744073709551615", "404 Not Found", "no open connection 18446744073709551615"),
    ("DELETE /v1/connections/x", "400 Bad Request", "bad connection id"),
    ("GET /v1/stats", "200 OK", ""),
    ("GET /v1/profile", "200 OK", ""),
    ("POST /v1/profile", "400 Bad Request", "missing ?path="),
    ("PUT /v1/profile?path=/nowhere/none.conf", "400 Bad Request", "profile /nowhere/none.conf: No such file or directory (os error 2)"),
    ("GET /v1/route", "400 Bad Request", "missing or bad ?target="),
    ("GET /v1/route?target=one.example", "200 OK", ""),
    ("GET /v1/trace?target=:::", "200 OK", ""),
    ("GET /v1/trace?target=one.example", "200 OK", ""),
    ("GET /v1/nothing", "404 Not Found", "not found"),
    ("DELETE /v1/status", "404 Not Found", "not found"),
];

#[tokio::test]
async fn every_endpoint_answers() {
    let cfg = crate::config::Config::parse(PROFILE).unwrap();
    let reloader = Reloader::start(Router::new(&cfg).unwrap(), &cfg, "/nowhere/unused.conf");
    let router = reloader.handle.current();
    for (request, expected, error) in REQUESTS {
        let (method, url) = request.split_once(' ').unwrap();
        let (path, query) = url.split_once('?').unwrap_or((url, ""));
        let (status, body) = answer(method, path, query, true, router.clone(), reloader.clone()).await.unwrap();
        assert_eq!(status, *expected, "{request}: {body}");
        if *method == *"HEAD" {
            assert_eq!(body, "");
            continue;
        }
        let body: serde_json::Value = serde_json::from_str(&body).unwrap_or_else(|e| panic!("{request}: {e}: {body}"));
        assert_eq!(body.get("error").map_or("", |e| e.as_str().unwrap()), *error, "{request}");
    }
    let (_, open) = answer("GET", "/v1/status", "", false, router, reloader).await.unwrap();
    let open: serde_json::Value = serde_json::from_str(&open).unwrap();
    assert_eq!(open.as_object().unwrap().keys().collect::<Vec<_>>(), ["pid", "ready"], "without the token only that it runs");
}

/// A request read before a reload swapped routers in changed the router being replaced: it was
/// answered 200 and nothing happened.
#[tokio::test]
async fn a_choice_made_during_a_reload_reaches_the_router_in_use() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-choice-reload-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    std::fs::write(dir.join("job.js"), "$done()").unwrap();
    let path = dir.join("test.conf").to_string_lossy().into_owned();
    std::fs::write(&path, PROFILE).unwrap();
    let cfg = crate::config::Config::parse(PROFILE).unwrap();
    let reloader = Reloader::start(Router::new(&cfg).unwrap(), &cfg, &path);
    let before = reloader.handle.current();
    reloader.reload("test").await.unwrap();
    assert!(!Arc::ptr_eq(&before, &reloader.handle.current()));
    for (path, query) in [("/v1/mode", "set=global"), ("/v1/global", "select=A"), ("/v1/scripts/job/enabled", "enabled=false")] {
        let (status, body) = answer("POST", path, query, true, before.clone(), reloader.clone()).await.unwrap();
        assert_eq!(status, "200 OK", "{path}: {body}");
    }
    let live = reloader.handle.current();
    assert_eq!((live.mode(), live.global_policy().as_str()), (Mode::Global, "A"));
    assert!(!live.scripts.is_enabled(&live.scripts.scripts[0]));
}
