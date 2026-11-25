//! What this core actually ended up doing, as opposed to what the profile asked for: whether
//! scripts run in the sandboxed worker or fell back into the core, whether it runs as root,
//! which enhanced-mode backend it uses, whether gateway forwarding and the MITM CA are in
//! place, where upstream DNS comes from. Each part records its own state when it changes.
//!
//! The states are in `GET /v1/status` (`capabilities`), are logged when they change, and are
//! written to `capabilities.json` in the log directory, which the diagnostics bundle collects;
//! a real-machine check reads them there instead of guessing from symptoms.
use std::collections::BTreeMap;
use std::sync::Mutex;

use serde::Serialize;
use serde_json::Value;

/// One capability's state: `state` is a short fixed word (`sandboxed`, `in-process`, `root`,
/// `off`, …) and `detail` says why, in words.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct Capability {
    pub state: String,
    #[serde(skip_serializing_if = "String::is_empty")]
    pub detail: String,
    pub since_ms: u64,
}

static STATES: Mutex<BTreeMap<String, Capability>> = Mutex::new(BTreeMap::new());

/// Records `name`'s state. Unchanged states are not rewritten or logged again.
pub fn set(name: &str, state: &str, detail: impl Into<String>) {
    let detail = crate::diag::redact(&detail.into());
    let snapshot = {
        let mut states = STATES.lock().unwrap();
        if states.get(name).is_some_and(|c| c.state == state && c.detail == detail) { return; }
        states.insert(name.to_string(), Capability { state: state.into(), detail: detail.clone(), since_ms: crate::live::now_ms() });
        serde_json::to_string_pretty(&*states).unwrap_or_default()
    };
    if detail.is_empty() { log::info!("capability {name}: {state}"); } else { log::info!("capability {name}: {state} ({detail})"); }
    if !cfg!(test) { write(&snapshot); }
}

/// Every recorded state, by name.
pub fn snapshot() -> Value {
    serde_json::to_value(&*STATES.lock().unwrap()).unwrap_or(Value::Null)
}

/// The state of one capability, if recorded.
pub fn get(name: &str) -> Option<Capability> {
    STATES.lock().unwrap().get(name).cloned()
}

/// `capabilities.json` beside the logs; written whole and renamed into place.
fn write(text: &str) {
    let dir = crate::diag::log_dir();
    if std::fs::create_dir_all(&dir).is_err() { return; }
    let path = dir.join("capabilities.json");
    let staging = dir.join(format!(".capabilities.{}.tmp", std::process::id()));
    if std::fs::write(&staging, text).is_ok() && std::fs::rename(&staging, &path).is_err() {
        let _ = std::fs::remove_file(&staging);
    }
}

/// The states known at startup: who the core runs as.
pub fn record_process() {
    let euid = unsafe { libc::geteuid() };
    let detail = if crate::privileged::remote() { format!("uid {euid}; routes, DNS and the tunnel through netops") } else { format!("uid {euid}") };
    set("privileges", if euid == 0 { "root" } else { "user" }, detail);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn states_are_kept_by_name_and_unchanged_ones_keep_their_time() {
        set("test-capability", "on", "first");
        let first = get("test-capability").unwrap();
        set("test-capability", "on", "first");
        assert_eq!(get("test-capability").unwrap().since_ms, first.since_ms);
        set("test-capability", "off", "");
        let now = get("test-capability").unwrap();
        assert_eq!((now.state.as_str(), now.detail.as_str()), ("off", ""));
        assert_eq!(snapshot()["test-capability"]["state"], "off");
        assert!(snapshot()["test-capability"].get("detail").is_none(), "empty details are left out");
    }
}
