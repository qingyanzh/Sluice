use super::*;
#[tokio::test]
async fn script_enforces_timer_and_http_callback_limits() {
    for source in [
        "for(let i=0;i<65;i++)setTimeout(()=>{},1000);$done({bad:true});",
        "for(let i=0;i<21;i++)$httpClient.get('http://127.0.0.1:6170/',()=>{});$done({bad:true});",
    ] {
        let mut script = ScriptConfig::parse("limited=type=dns,script-path=limited.js,timeout=0.1").unwrap();
        script.source = Some(source.into());
        let host = ScriptHost::new(&crate::config::Config { scripts: vec![script.clone()], ..Default::default() });
        let output = host.execute(&script, json!({})).await;
        assert!(output.run.error.is_some());
        assert_eq!(output.value, json!({}));
    }
}
