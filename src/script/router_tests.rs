use super::*;
fn router(text: &str, sources: &[&str]) -> Arc<Router> {
    let mut cfg = crate::config::Config::parse(text).unwrap();
    for (script, source) in cfg.scripts.iter_mut().zip(sources) {
        script.source = Some((*source).into());
    }
    let router = Arc::new(Router::new(&cfg).unwrap());
    router.scripts.bind(&router);
    router
}
#[tokio::test]
async fn script_rules_cache_per_decision_resolve_and_bypass_internal_requests() {
    let router=router("[Script]\ncheck=type=rule,script-path=rule.js,timeout=0.1\n[Rule]\nSCRIPT,check,REJECT,requires-resolve\nSCRIPT,check,REJECT,requires-resolve\nFINAL,DIRECT\n",&["const n=Number($persistentStore.read('n')||0)+1;$persistentStore.write(String(n),'n');$done({matched:n===1 && $request.dnsResult==='203.0.113.7' && $request.destPort===443});"]);
    let target = crate::util::Target::new("203.0.113.7", 443);
    let ctx = crate::rule::ConnInfo::default();
    assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "REJECT");
    assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "DIRECT");
    assert_eq!(router.scripts.store.read("rule.js", "n").as_deref(), Some("2"), "repeated rules share one decision's cache");
    let mut ctx = crate::rule::ConnInfo::default();
    ctx.internal = true;
    assert_eq!(router.decide_with(&target, &ctx).await.unwrap().policy, "DIRECT");
    assert_eq!(router.scripts.store.read("rule.js", "n").as_deref(), Some("2"));
}
#[tokio::test]
async fn script_rule_timeout_falls_through_and_global_switch_disables_execution() {
    let text = "[Script]\ncheck=type=rule,script-path=rule.js,timeout=0.02\n[Rule]\nSCRIPT,check,REJECT\nFINAL,DIRECT\n";
    let router = router(text, &["while(true){}"]);
    assert_eq!(router.decide(&crate::util::Target::new("203.0.113.7", 80)).await.unwrap().policy, "DIRECT");
    let router = router_tests::router(&format!("[General]\nscripting=false\n{text}"), &["$done({matched:true});"]);
    assert_eq!(router.decide(&crate::util::Target::new("203.0.113.7", 80)).await.unwrap().policy, "DIRECT");
}
#[test]
fn script_dns_answers_are_exclusive_and_typed_and_cron_uses_fixed_clock() {
    assert!(matches!(dns::answer(&json!({"address":"203.0.113.8"})).unwrap(), dns::Answer::Addresses(_, None)));
    assert!(matches!(dns::answer(&json!({"addresses":["203.0.113.8","2001:db8::8"],"ttl":30})).unwrap(), dns::Answer::Addresses(_, Some(30))));
    assert!(matches!(dns::answer(&json!({"server":"1.1.1.1"})).unwrap(), dns::Answer::Servers(_)));
    assert!(matches!(dns::answer(&json!({})).unwrap(), dns::Answer::Fallback));
    for v in [json!({"address":"1.1.1.1","server":"8.8.8.8"}), json!({"address":"bad"}), json!({"addresses":[]}), json!({"address":"1.1.1.1","ttl":-1})] {
        assert!(dns::answer(&v).is_err());
    }
    let at = |t: &str| t.parse::<jiff::Timestamp>().unwrap().in_tz("UTC").unwrap();
    let start = at("2026-11-21T10:00:29Z");
    assert_eq!(parse_cron("*/10 * * * * *").unwrap().find_next_occurrence(&start, false).unwrap(), at("2026-11-21T10:00:30Z"));
    assert_eq!(parse_cron("5 * * * *").unwrap().find_next_occurrence(&start, false).unwrap(), at("2026-11-21T10:05:00Z"));
}
#[tokio::test]
async fn script_events_notifications_are_buffered_and_recursion_is_rejected() {
    let router=router("[Script]\nnotify=type=event,script-path=event.js,event-name=engine-started,timeout=0.1\nlistener=type=event,script-path=listener.js,event-name=notification,timeout=0.1\n[Rule]\nFINAL,DIRECT\n",&["$notification.post('script-test','subtitle','body',{url:'https://example.org'});$done();","$notification.post('recursive','','');$done();"]);
    let mut events = crate::live::subscribe();
    router.scripts.fire_event("engine-started", json!({}));
    let note = tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            let e = events.recv().await.unwrap();
            if e.kind == "notification" && e.data.contains("script-test") {
                break e;
            }
        }
    })
    .await
    .unwrap();
    assert!(note.data.contains("subtitle"));
    assert!(notifications().as_array().unwrap().iter().any(|n| n["title"] == "script-test"));
    tokio::time::timeout(Duration::from_secs(2), async {
        loop {
            if router.scripts.last.lock().get("listener").is_some() {
                break;
            }
            tokio::task::yield_now().await;
        }
    })
    .await
    .unwrap();
    assert!(router.scripts.last.lock()["listener"].back().is_some_and(|run| run.error.is_some()));
}

#[tokio::test]
async fn retired_router_cannot_start_an_event_script() {
    let router = router("[Script]\nnotify=type=event,script-path=event.js,event-name=engine-started,timeout=0.1\n[Rule]\nFINAL,DIRECT\n", &["$done();"]);
    router.retire();
    router.scripts.fire_event("engine-started", json!({}));
    let executed = tokio::time::timeout(Duration::from_millis(300), async {
        while router.scripts.status()["scripts"][0]["last"].is_null() {
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
    })
    .await;
    assert!(executed.is_err(), "a retired configuration cannot begin event work");
}
#[test]
fn script_references_must_exist_and_have_the_right_type() {
    for text in ["[Rule]\nSCRIPT,missing,REJECT\nFINAL,DIRECT\n", "[Host]\na=script:missing\n[Rule]\nFINAL,DIRECT\n"] {
        assert!(Router::new(&crate::config::Config::parse(text).unwrap()).is_err());
    }
    assert!(crate::dns::Resolver::new(&crate::config::Config::parse("[DNS Rule]\n{\"match\":\"SCRIPT,s\",\"servers\":[\"1.1.1.1\"]}\n").unwrap()).is_err());
}
