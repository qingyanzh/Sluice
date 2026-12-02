//! Std-only so the same real-process tests run on Linux without linking the core.
#[path = "../benches/soak/resource.rs"]
mod resource;
use std::io::{BufRead, BufReader, Write};
use std::path::PathBuf;
use std::process::{Child, Command, Stdio};
use std::sync::atomic::{AtomicU64, Ordering};

#[test]
fn directory_read_errors_are_not_counted_as_descriptors() {
    let readings = vec![Ok(()), Err(std::io::Error::other("directory read failed"))];
    assert!(resource::count_readings(readings.into_iter(), "fd fixture")
        .unwrap_err()
        .to_string()
        .contains("directory read failed"));
}

struct Directory(PathBuf);
impl Directory {
    fn new() -> Self {
        static NEXT: AtomicU64 = AtomicU64::new(0);
        let path = std::env::temp_dir().join(format!(
            "sluice-sampling-{}-{}-{}",
            std::process::id(),
            std::time::SystemTime::now()
                .duration_since(std::time::UNIX_EPOCH)
                .unwrap()
                .as_nanos(),
            NEXT.fetch_add(1, Ordering::Relaxed)
        ));
        std::fs::create_dir(&path).unwrap();
        Self(path)
    }
}
impl Drop for Directory {
    fn drop(&mut self) {
        let _ = std::fs::remove_dir_all(&self.0);
    }
}
fn proc_fixture() -> Directory {
    let dir = Directory::new();
    std::fs::write(dir.0.join("status"), "VmRSS:\t2048 kB\nThreads:\t1\n").unwrap();
    for name in ["task", "fd"] {
        std::fs::create_dir(dir.0.join(name)).unwrap();
        std::fs::write(dir.0.join(name).join("1"), "").unwrap();
    }
    dir
}

#[test]
fn linux_status_requires_positive_unambiguous_values_and_kib() {
    assert_eq!(
        resource::parse_status("Name: fixture\nVmRSS:\t2048 kB\nThreads:\t1\n").unwrap(),
        (2048, 1)
    );
    for status in [
        "",
        "Threads: 2",
        "VmRSS: 0 kB\nThreads: 1",
        "VmRSS: 3 MB\nThreads: 1",
        "VmRSS: 3\nThreads: 1",
        "VmRSS: 3 kB extra\nThreads: 1",
        "VmRSS: 3 kB\nVmRSS: 4 kB\nThreads: 1",
        "VmRSS: 3 kB\nThreads: 1\nThreads: 2",
        "VmRSS: 3 kB\nThreads: 0",
        "VmRSS: 3 kB\nThreads: 1 garbage",
        "VmRSS: -1 kB\nThreads: 2",
        "VmRSS: 18446744073709551616 kB\nThreads: 2",
    ] {
        assert!(
            resource::parse_status(status).is_err(),
            "accepted {status:?}"
        );
    }
}
#[test]
fn proc_sampling_cross_checks_even_one_thread_and_preserves_read_errors() {
    let dir = proc_fixture();
    let sample = resource::sample_proc(&dir.0).unwrap();
    assert_eq!((sample.rss_kb, sample.threads, sample.fds), (2048, 1, 1));
    std::fs::write(dir.0.join("task/2"), "").unwrap();
    assert!(resource::sample_proc(&dir.0)
        .unwrap_err()
        .to_string()
        .contains("disagree after 3 attempts"));
    std::fs::remove_file(dir.0.join("task/2")).unwrap();
    std::fs::remove_file(dir.0.join("fd/1")).unwrap();
    assert!(resource::sample_proc(&dir.0).is_err());
    std::fs::remove_file(dir.0.join("status")).unwrap();
    assert!(resource::sample_proc(&dir.0)
        .unwrap_err()
        .to_string()
        .contains("status"));
    assert!(resource::count_entries(&dir.0.join("missing")).is_err());
    assert!(resource::count_entries(&dir.0.join("task/1")).is_err());
}
#[test]
fn ps_parsers_reject_empty_zero_and_malformed_process_rows() {
    assert_eq!(resource::parse_ps_rss("  2048\n").unwrap(), 2048);
    for text in ["", "0", "-3", "3 kB", "3\n4", "18446744073709551616"] {
        assert!(resource::parse_ps_rss(text).is_err());
    }
    let ps = "USER     PID   TT   %CPU STAT PRI     STIME     UTIME COMMAND\nuser       7   ??    0.0 S    31T   0:00.00   0:00.00 fixture\n           7         0.0 S    31T   0:00.00   0:00.00 \n";
    assert_eq!(resource::parse_ps_threads(ps, 7).unwrap(), 2);
    assert!(resource::parse_ps_threads(ps, 8).is_err());
    for text in ["", "7", "USER PID STAT\nuser 7 S", "8 S", "7 S garbage"] {
        assert!(
            resource::parse_ps_threads(text, 7).is_err(),
            "accepted {text:?}"
        );
    }
}
#[test]
fn commands_fail_on_missing_program_nonzero_signal_stderr_and_bad_utf8() {
    assert!(resource::command("/no-such-sluice-sampling-program", &[]).is_err());
    for script in [
        "exit 9",
        "kill -TERM $$",
        "echo warning >&2",
        "printf '\\377'",
    ] {
        assert!(
            resource::command("/bin/sh", &["-c", script]).is_err(),
            "accepted {script}"
        );
    }
    assert_eq!(
        resource::command("/bin/sh", &["-c", "printf 2048"]).unwrap(),
        "2048"
    );
}

struct Fixture {
    child: Child,
    output: std::sync::mpsc::Receiver<String>,
    reader: Option<std::thread::JoinHandle<()>>,
}
impl Fixture {
    fn spawn(mode: &str) -> Self {
        let mut child = Command::new(std::env::current_exe().unwrap())
            .args([
                "--ignored",
                "--exact",
                "sample_fixture_child",
                "--nocapture",
            ])
            .env("SLUICE_SAMPLING_CHILD", mode)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::inherit())
            .spawn()
            .unwrap();
        let stdout = child.stdout.take().unwrap();
        let (send, output) = std::sync::mpsc::channel();
        let reader = std::thread::spawn(move || {
            for line in BufReader::new(stdout).lines() {
                match line {
                    Ok(line) => {
                        if send.send(line).is_err() {
                            break;
                        }
                    }
                    Err(_) => break,
                }
            }
        });
        Self {
            child,
            output,
            reader: Some(reader),
        }
    }
    fn start() -> Self {
        let mut result = Self::spawn("1");
        result.reading();
        result
    }
    fn read_with_timeout(
        &mut self,
        timeout: std::time::Duration,
    ) -> Result<(u64, usize, usize), String> {
        let deadline = std::time::Instant::now() + timeout;
        loop {
            let line = self
                .output
                .recv_timeout(deadline.saturating_duration_since(std::time::Instant::now()))
                .map_err(|e| format!("fixture output: {e}"))?;
            if let Some(values) = line.strip_prefix("SAMPLE ") {
                let v: Vec<u64> = values
                    .split_whitespace()
                    .map(|n| n.parse().unwrap())
                    .collect();
                return Ok((v[0], v[1] as usize, v[2] as usize));
            }
        }
    }
    fn reading(&mut self) -> (u64, usize, usize) {
        self.read_with_timeout(std::time::Duration::from_secs(5))
            .expect("fixture failed to produce a sample")
    }
    fn grow(&mut self) -> (u64, usize, usize) {
        writeln!(self.child.stdin.as_mut().unwrap(), "grow").unwrap();
        self.reading()
    }
}
impl Drop for Fixture {
    fn drop(&mut self) {
        let _ = self.child.kill();
        let _ = self.child.wait();
        if let Some(reader) = self.reader.take() {
            reader.join().unwrap();
        }
    }
}
#[test]
fn stalled_child_has_a_deadline_and_is_reaped() {
    let mut fixture = Fixture::spawn("silent");
    assert!(fixture
        .read_with_timeout(std::time::Duration::from_millis(50))
        .is_err());
    fixture.child.kill().unwrap();
    fixture.child.wait().unwrap();
    assert!(fixture.child.try_wait().unwrap().is_some());
}

#[test]
fn actual_sampler_tracks_resources_in_an_isolated_child() {
    let mut fixture = Fixture::start();
    writeln!(fixture.child.stdin.as_mut().unwrap(), "sample").unwrap();
    let base = fixture.reading();
    let grown = fixture.grow();
    assert!(base.0 > 0 && base.1 > 0 && base.2 > 0);
    assert!(
        grown.0 > base.0,
        "memory allocation missing: {base:?} -> {grown:?}"
    );
    assert_eq!(grown.1, base.1 + 7, "persistent files must be counted");
    assert_eq!(grown.2, base.2 + 3, "persistent threads must be counted");
    #[cfg(target_os = "linux")]
    {
        let path = PathBuf::from(format!("/proc/{}", fixture.child.id()));
        let sample = resource::sample_proc(&path).unwrap();
        assert_eq!((sample.fds, sample.threads), (grown.1 - 1, grown.2)); // reader handle is in the parent
        let pid = fixture.child.id();
        fixture.child.kill().unwrap();
        fixture.child.wait().unwrap();
        assert!(resource::sample_proc(std::path::Path::new(&format!("/proc/{pid}"))).is_err());
    }
}

#[test]
#[ignore = "subprocess fixture, launched explicitly by the real-process test"]
fn sample_fixture_child() {
    if std::env::var("SLUICE_SAMPLING_CHILD").as_deref() == Ok("silent") {
        loop {
            std::thread::park();
        }
    }
    assert_eq!(std::env::var("SLUICE_SAMPLING_CHILD").as_deref(), Ok("1"));
    let mut files = Vec::new();
    let mut threads = Vec::new();
    let mut memory = Vec::new();
    let mut input = BufReader::new(std::io::stdin());
    loop {
        let sample = resource::sample_current().unwrap();
        println!("SAMPLE {} {} {}", sample.rss_kb, sample.fds, sample.threads);
        std::io::stdout().flush().unwrap();
        let mut line = String::new();
        if input.read_line(&mut line).unwrap() == 0 {
            break;
        }
        if line.trim() == "grow" {
            files.extend((0..7).map(|_| std::fs::File::open("/dev/null").unwrap()));
            let (ready, started) = std::sync::mpsc::channel();
            for _ in 0..3 {
                let ready = ready.clone();
                threads.push(std::thread::spawn(move || {
                    ready.send(()).unwrap();
                    loop {
                        std::thread::park();
                    }
                }));
            }
            for _ in 0..3 {
                started.recv().unwrap();
            }
            memory = vec![0u8; 16 * 1024 * 1024];
            for page in memory.chunks_mut(4096) {
                page[0] = 1;
            }
        }
        std::hint::black_box((&files, &threads, &memory));
    }
}
