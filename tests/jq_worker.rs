//! jq filters in the process they run in: `sluice script-worker`, spoken to over its pipes as the
//! kernel does. A filter that never ends must take the worker with it, promptly.
use serde_json::{json, Value};
use std::io::{Read, Write};
use std::process::{Child, Command, Stdio};
use std::time::{Duration, Instant};

struct Worker(Child);

impl Worker {
    fn start() -> Self {
        let child = Command::new(env!("CARGO_BIN_EXE_sluice"))
            .arg("script-worker")
            .env_clear()
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let mut worker = Worker(child);
        assert_eq!(worker.read(), Some(json!("Ready")));
        worker
    }

    fn read(&mut self) -> Option<Value> {
        let out = self.0.stdout.as_mut().unwrap();
        let mut size = [0; 4];
        out.read_exact(&mut size).ok()?;
        let mut frame = vec![0; u32::from_be_bytes(size) as usize];
        out.read_exact(&mut frame).ok()?;
        serde_json::from_slice(&frame).ok()
    }

    /// The worker's answer, or `None` when it ended instead.
    fn jq(&mut self, filter: &str, body: &str) -> Option<Value> {
        let job = json!({"name": "jq", "kind": "jq", "path": "jq", "source": filter, "source_error": null, "argument": "", "debug": false,
                         "limit_ms": 300, "globals": {"body": body}});
        let frame = serde_json::to_vec(&json!({"Start": {"run": 1, "job": job}})).unwrap();
        let input = self.0.stdin.as_mut().unwrap();
        input.write_all(&(frame.len() as u32).to_be_bytes()).unwrap();
        input.write_all(&frame).unwrap();
        self.read().map(|answer| answer["Done"].clone())
    }
}

impl Drop for Worker {
    fn drop(&mut self) {
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

#[test]
fn a_worker_answers_filter_after_filter() {
    let mut worker = Worker::start();
    let done = worker.jq(r#"del(.data[] | select(.type == "ad"))"#, r#"{"data":[{"type":"ad"},{"id":9007199254740993}]}"#).unwrap();
    assert_eq!(done["value"]["body"], r#"{"data":[{"id":9007199254740993}]}"#);
    let done = worker.jq(".a", "<html>").unwrap();
    assert!(done["value"]["body"].is_null() && done["run"]["error"].as_str().unwrap().contains("not JSON"), "{done}");
    assert_eq!(worker.jq("empty", "{}").unwrap()["value"]["body"], Value::Null);
}

/// As deep as `script::jq::check` accepts: its 8 KB of brackets.
#[test]
fn a_filter_the_kernel_accepts_does_not_end_the_worker() {
    let mut worker = Worker::start();
    let nested = |open: &str, close: &str| format!("{}.{}", open.repeat(4000), close.repeat(4000));
    for (filter, answer) in [(nested("(", ")"), "1"), (format!("{}1", "1+".repeat(4000)), "4001")] {
        let done = worker.jq(&filter, "1").expect("the worker lives on");
        assert_eq!(done["value"]["body"], answer, "{done}");
    }
}

#[test]
fn a_filter_without_end_ends_the_worker() {
    for filter in ["def f: f; f", r#"[limit(100000; repeat("x" * 1000000))] | length"#, "last(range(1e15))"] {
        let mut worker = Worker::start();
        let started = Instant::now();
        assert_eq!(worker.jq(filter, "1"), None, "{filter}");
        assert!(started.elapsed() < Duration::from_secs(5), "{filter}");
        assert_eq!(worker.0.wait().unwrap().code(), Some(4), "{filter}");
    }
}
