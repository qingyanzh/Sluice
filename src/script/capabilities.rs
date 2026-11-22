//! Process-local capability bridge. No control API sockets or host filesystem access.
use super::*;
use rquickjs::Ctx;
pub(super) fn install(ctx: &Ctx<'_>, job: &Job) -> Result<()> {
    let router=job.router.clone();let script=job.script.clone();
    let posts=std::sync::atomic::AtomicUsize::new(0);
    ctx.globals().set("__notify",Function::new(ctx.clone(),move |payload:String| -> String {if posts.fetch_add(1,std::sync::atomic::Ordering::Relaxed)>=50 {return "notification limit exceeded".into();} events::post(&script,router.clone(),&payload).err().map(|e| e.to_string()).unwrap_or_default()})?)?;
    let router=job.router.clone();let handle=job.handle.clone();
    ctx.globals().set("__cap",Function::new(ctx.clone(),move |operation:String,args:String| -> String {
        let args:Value=serde_json::from_str(&args).unwrap_or(Value::Null);
        let value=(|| -> Result<Value> {
            if operation=="ungzip" {
                let bytes=http::patched_body(&args[0],16*1024*1024)?;
                return Ok(json!(http::decoded_body(&bytes,Some("gzip"),16*1024*1024)?));
            }
            let router=router.upgrade().ok_or_else(|| anyhow!("router unavailable"))?;
            let text=|i:usize| args[i].as_str().unwrap_or("");
            Ok(match operation.as_str() {
                "geoip"=>json!(text(0).parse().ok().and_then(|ip| router.country(ip))),
                "ipasn"=>json!(text(0).parse().ok().and_then(|ip| router.asn_of(ip))),
                "ipaso"=>json!(text(0).parse().ok().and_then(|ip| router.asn_organization(ip))),
                "network"=>router.script_network(),
                "select"=>json!(router.select(text(0),text(1)).is_ok()),
                "groups"=>json!(router.groups().into_iter().map(|g| json!({"name":g.name,"selected":g.selected,"policies":g.options.into_iter().map(|o| o.name).collect::<Vec<_>>()})).collect::<Vec<_>>()),
                "mode"=>json!(router.mode().name()),
                "set-mode"=>if let Some(mode)=crate::router::Mode::parse(text(0)) {router.set_mode(mode);json!(true)} else {json!(false)},
                "guard"=>serde_json::from_str(&router.guard().status_json(&|p| router.guard_policy_nodes(p)))?,
                "retest"=>{
                    let group=text(0).to_string();
                    if !router.groups().iter().any(|g|g.name==group) {return Ok(json!(false));}
                    // One check per group at a time, whoever asks: a script calling this in a
                    // loop must not start a probe batch per call.
                    static RETESTING: std::sync::Mutex<Vec<String>> = std::sync::Mutex::new(Vec::new());
                    if RETESTING.lock().unwrap().contains(&group) {return Ok(json!(true));}
                    RETESTING.lock().unwrap().push(group.clone());
                    handle.spawn(async move {
                        router.check_group(&group).await;
                        RETESTING.lock().unwrap().retain(|g| g != &group);
                    });
                    json!(true)
                },
                _=>json!(false),
            })
        })();
        value.unwrap_or(Value::Null).to_string()
    })?)?;
    ctx.eval::<(),_>(include_str!("capabilities.js"))?;
    Ok(())
}
