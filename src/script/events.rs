use super::*;
use parking_lot::Mutex;
use std::{collections::VecDeque, sync::OnceLock, time::Duration};
#[derive(Clone, Debug, Serialize)]
pub struct Notification {
    pub id: String,
    pub time_ms: u64,
    pub script: String,
    pub title: String,
    pub subtitle: String,
    pub body: String,
    pub options: Value,
}
fn buffer() -> &'static Mutex<VecDeque<Notification>> {
    static BUFFER: OnceLock<Mutex<VecDeque<Notification>>> = OnceLock::new();
    BUFFER.get_or_init(Default::default)
}
pub fn notifications() -> Value {
    json!(*buffer().lock())
}
/// The notification a script asks for, or why it may not post it.
pub(super) fn requested(script: &ScriptConfig, payload: &str) -> Result<Notification> {
    anyhow::ensure!(script.event_name.as_deref() != Some("notification"), "notification event scripts cannot post notifications");
    anyhow::ensure!(payload.len() <= 64 * 1024, "notification too large");
    let value: Value = serde_json::from_str(payload)?;
    anyhow::ensure!(value["options"].is_object() || value["options"].is_null(), "notification options must be an object");
    for key in ["url", "action", "text"] {
        anyhow::ensure!(value["options"].get(key).is_none_or(Value::is_string), "notification {key} must be text");
    }
    Ok(Notification {
        id: format!("{:016x}", rand::random::<u64>()),
        time_ms: crate::live::now_ms(),
        script: script.name.clone(),
        title: value["title"].as_str().unwrap_or("").into(),
        subtitle: value["subtitle"].as_str().unwrap_or("").into(),
        body: value["body"].as_str().unwrap_or("").into(),
        options: value["options"].clone(),
    })
}
pub(super) fn post(script: &ScriptConfig, router: Weak<Router>, payload: &str) -> Result<()> {
    let note = requested(script, payload)?;
    let data = json!({"title":note.title,"subtitle":note.subtitle,"body":note.body,"script-options":note.options});
    {
        let mut notes = buffer().lock();
        notes.push_back(note.clone());
        while notes.len() > 50 {
            notes.pop_front();
        }
    }
    crate::live::publish("notification", &serde_json::to_string(&note)?);
    log::info!("script {} notification: {} {} {}", note.script, note.title, note.subtitle, note.body);
    if let Some(router) = router.upgrade() {
        router.scripts.fire_event("notification", data);
    }
    Ok(())
}
impl ScriptHost {
    pub fn fire_event(&self, name: &str, data: Value) {
        if !self.enabled {
            return;
        }
        let Some(router) = self.router.read().upgrade() else {
            return;
        };
        for script in self.scripts.iter().filter(|s| self.is_enabled(s) && s.kind == "event" && s.event_name.as_deref() == Some(name)) {
            let script = script.clone();
            let router = router.clone();
            let data = data.clone();
            let name = name.to_string();
            if let Some(handle) = self.runtime.read().clone() {
                handle.spawn(async move {
                    router.script_event(&script, json!({"$event":{"name":name,"data":data}})).await;
                });
            }
        }
    }
    pub fn start_cron(&self, stopped: &tokio_util::sync::CancellationToken) {
        if !self.enabled || self.cron_started.swap(true, std::sync::atomic::Ordering::AcqRel) {
            return;
        }
        let weak = self.router.read().clone();
        for script in self.scripts.iter().filter(|s| s.kind == "cron") {
            let Ok(cron) = parse_cron(script.cronexp.as_deref().unwrap_or("")) else {
                continue;
            };
            let stopped = stopped.clone();
            let weak = weak.clone();
            let script = script.clone();
            tokio::spawn(async move {
                let mut triggered = VecDeque::new();
                let mut warned = false;
                loop {
                    let now = jiff::ZonedDateTime::now();
                    let Ok(next) = cron.find_next_occurrence(&now, false) else {
                        break;
                    };
                    let Ok(delay) = Duration::try_from(next.duration_since(&now)) else {
                        break;
                    };
                    // Recheck the wall clock frequently. A wake skips missed occurrences.
                    let target = next.timestamp().as_millisecond();
                    let mut wait = delay;
                    loop {
                        tokio::select! {_=stopped.cancelled()=>return, _=tokio::time::sleep(wait.min(Duration::from_secs(1)))=>{}}
                        let wall = jiff::Timestamp::now().as_millisecond();
                        if wall >= target {
                            break;
                        }
                        wait = Duration::from_millis((target - wall) as u64);
                    }
                    if jiff::Timestamp::now().as_millisecond() - target > 1500 {
                        continue;
                    }
                    let Some(router) = weak.upgrade() else {
                        break;
                    };
                    let now = Instant::now();
                    while triggered.front().is_some_and(|t| now.duration_since(*t) >= Duration::from_secs(3600)) {
                        triggered.pop_front();
                    }
                    triggered.push_back(now);
                    if triggered.len() > 10 && !warned {
                        log::warn!("cron script {} triggered more than 10 times per hour", script.name);
                        warned = true;
                    } else if triggered.len() <= 10 {
                        warned = false;
                    }
                    tokio::select! {_=stopped.cancelled()=>return,_=router.scripts.execute(&script,json!({}))=>{}}
                }
            });
        }
    }
}
