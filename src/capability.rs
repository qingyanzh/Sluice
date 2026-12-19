//! What this core actually ended up doing, as opposed to what the profile asked for: whether
//! scripts run in the sandboxed worker or fell back into the core, whether it runs as root,
//! which enhanced-mode backend it uses, whether gateway forwarding and the MITM CA are in
//! place, where upstream DNS comes from. Each part records its own state when it changes.
//!
//! The states are in `GET /v1/status` (`capabilities`), are logged when they change, and are
//! written to `capabilities.json` in the log directory, which the diagnostics bundle collects;
//! a real-machine check reads them there instead of guessing from symptoms.
use parking_lot::Mutex;
use std::collections::BTreeMap;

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

/// Only a core that runs records the file. `check`, `catalog` and the other one-shot commands
/// the app starts build the same parts, and would overwrite the running core's states.
static RECORDING: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

/// Records `name`'s state. Unchanged states are not rewritten or logged again.
pub fn set(name: &str, state: &str, detail: impl Into<String>) {
    let detail = crate::diag::redact(&detail.into());
    let snapshot = {
        let mut states = STATES.lock();
        if states.get(name).is_some_and(|c| c.state == state && c.detail == detail) {
            return;
        }
        states.insert(name.to_string(), Capability { state: state.into(), detail: detail.clone(), since_ms: crate::live::now_ms() });
        serde_json::to_string_pretty(&*states).unwrap_or_default()
    };
    if detail.is_empty() {
        log::info!("capability {name}: {state}");
    } else {
        log::info!("capability {name}: {state} ({detail})");
    }
    if !cfg!(test) && RECORDING.load(std::sync::atomic::Ordering::Acquire) {
        write(&snapshot);
    }
}

/// Every recorded state, by name.
pub fn snapshot() -> Value {
    serde_json::to_value(&*STATES.lock()).unwrap_or(Value::Null)
}

/// Evidence supplied by a subsystem's existing audit, not a second policy engine.
#[derive(Clone, Debug, serde::Serialize, PartialEq, Eq)]
pub struct Check {
    pub checked: usize,
    pub failed: usize,
    pub unknown: usize,
    pub repaired: usize,
    pub checked_ms: u64,
}
impl Check {
    pub fn state(&self) -> &'static str {
        if self.failed > 0 {
            "degraded"
        } else if self.unknown > 0 {
            "unknown"
        } else if self.checked == 0 {
            "not_applicable"
        } else {
            "passed"
        }
    }
}
static CHECKS: Mutex<BTreeMap<String, Check>> = Mutex::new(BTreeMap::new());

pub fn record_check(name: &'static str, checked: usize, failed: usize, unknown: usize, repaired: usize) {
    let report = Check { checked, failed, unknown, repaired, checked_ms: crate::live::now_ms() };
    CHECKS.lock().insert(name.to_string(), report.clone());
    // Persist stable evidence through the existing capability file and diagnostic path.
    // checked_ms remains live-only; identical checks do not rewrite the file every round.
    set(&format!("check/{name}"), report.state(), format!("checked={checked}; failed={failed}; unknown={unknown}; repaired={repaired}"));
    let key = format!("selfcheck/{name}");
    crate::problem::set(
        &key,
        (failed > 0).then(|| crate::problem::Problem::new(crate::problem::Code::NetworkProtectionFailed).about("selfcheck", name).count(failed)),
    );
}

pub fn checks() -> Value {
    let checks = CHECKS.lock();
    serde_json::to_value(
        checks
            .iter()
            .map(|(name, check)| {
                (
                    name,
                    serde_json::json!({
                        "state":check.state(), "checked":check.checked, "failed":check.failed,
                        "unknown":check.unknown, "repaired":check.repaired, "checked_ms":check.checked_ms
                    }),
                )
            })
            .collect::<BTreeMap<_, _>>(),
    )
    .unwrap_or(Value::Null)
}

/// The state of one capability, if recorded.
pub fn get(name: &str) -> Option<Capability> {
    STATES.lock().get(name).cloned()
}

/// `capabilities.json` beside the logs; written whole and renamed into place.
fn write(text: &str) {
    let dir = crate::diag::log_dir();
    if std::fs::create_dir_all(&dir).is_err() {
        return;
    }
    let path = dir.join("capabilities.json");
    let staging = dir.join(format!(".capabilities.{}.tmp", std::process::id()));
    if std::fs::write(&staging, text).is_ok() && std::fs::rename(&staging, &path).is_err() {
        let _ = std::fs::remove_file(&staging);
    }
}

/// The states known at startup: who the core runs as.
pub fn record_process() {
    RECORDING.store(true, std::sync::atomic::Ordering::Release);
    let euid = unsafe { libc::geteuid() };
    let detail = if crate::privileged::remote() { format!("uid {euid}; routes, DNS and the tunnel through netops") } else { format!("uid {euid}") };
    set("privileges", if euid == 0 { "root" } else { "user" }, detail);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn self_check_distinguishes_failure_unknown_repair_and_inapplicability() {
        let report = |checked, failed, unknown, repaired| Check { checked, failed, unknown, repaired, checked_ms: 0 };
        assert_eq!(report(0, 0, 0, 0).state(), "not_applicable");
        assert_eq!(report(3, 0, 0, 1).state(), "passed");
        assert_eq!(report(3, 0, 1, 0).state(), "unknown");
        assert_eq!(report(3, 1, 1, 0).state(), "degraded");
        record_check("test-check", 3, 1, 0, 0);
        assert_eq!(checks()["test-check"]["state"], "degraded");
        record_check("test-check", 3, 0, 0, 1);
        assert_eq!(checks()["test-check"]["repaired"], 1);
        record_check("test-check", 0, 0, 0, 0);
        assert_eq!(checks()["test-check"]["state"], "not_applicable");
    }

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
