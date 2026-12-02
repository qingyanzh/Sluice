//! Resource readings for the loopback soak, in KiB and counts. Invalid readings are errors,
//! never zero samples. FD counts include the listing handle when sampling this process.
use std::fmt;
use std::path::Path;

#[derive(Debug)]
pub struct SamplingError(String);
impl fmt::Display for SamplingError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        self.0.fmt(f)
    }
}
impl std::error::Error for SamplingError {}
type Result<T> = std::result::Result<T, SamplingError>;

#[derive(Debug)]
pub struct Resources {
    pub rss_kb: u64,
    pub fds: usize,
    pub threads: usize,
}

fn error(context: impl fmt::Display, detail: impl fmt::Display) -> SamplingError {
    SamplingError(format!("{context}: {detail}"))
}
fn positive(value: &str, context: &str) -> Result<u64> {
    if value.is_empty() || !value.bytes().all(|b| b.is_ascii_digit()) {
        return Err(error(
            context,
            format!("expected positive integer, got {value:?}"),
        ));
    }
    value
        .parse::<u64>()
        .ok()
        .filter(|n| *n > 0)
        .ok_or_else(|| error(context, "zero or overflowing reading"))
}

// Kept available in tests on macOS so malformed Linux samples are checked there too.
#[cfg(any(target_os = "linux", test))]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
fn field<'a>(status: &'a str, name: &str) -> Result<&'a str> {
    let mut matches = status.lines().filter_map(|line| line.strip_prefix(name));
    let value = matches.next().ok_or_else(|| error(name, "missing field"))?;
    if matches.next().is_some() {
        return Err(error(name, "duplicate field"));
    }
    Ok(value.trim())
}
#[cfg(any(target_os = "linux", test))]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn parse_status(status: &str) -> Result<(u64, usize)> {
    let rss = field(status, "VmRSS:")?;
    let parts: Vec<_> = rss.split_ascii_whitespace().collect();
    let kb = match parts.as_slice() {
        [number, "kB"] => positive(number, "VmRSS")?,
        _ => {
            return Err(error(
                "VmRSS",
                format!("expected integer in kB, got {rss:?}"),
            ))
        }
    };
    let threads = positive(field(status, "Threads:")?, "Threads")?;
    let threads = usize::try_from(threads).map_err(|e| error("Threads", e))?;
    Ok((kb, threads))
}

pub fn count_entries(path: &Path) -> Result<usize> {
    let entries = std::fs::read_dir(path).map_err(|e| error(path.display(), e))?;
    count_readings(entries, &path.display().to_string())
}
pub(crate) fn count_readings<T>(
    entries: impl Iterator<Item = std::io::Result<T>>,
    context: &str,
) -> Result<usize> {
    let mut count = 0;
    for entry in entries {
        entry.map_err(|e| error(context, e))?;
        count += 1;
    }
    if count == 0 {
        return Err(error(context, "empty resource directory"));
    }
    Ok(count)
}

/// Check the status thread count against task directories. Reads are not atomic: retry
/// a disagreement three times, rather than accepting a persistent mismatch or a zero.
#[cfg(any(target_os = "linux", test))]
#[cfg_attr(not(target_os = "linux"), allow(dead_code))]
pub fn sample_proc(directory: &Path) -> Result<Resources> {
    let status_path = directory.join("status");
    let task_path = directory.join("task");
    let read_status = || -> Result<(u64, usize)> {
        let text =
            std::fs::read_to_string(&status_path).map_err(|e| error(status_path.display(), e))?;
        parse_status(&text).map_err(|e| error(status_path.display(), e))
    };
    let mut mismatch = String::new();
    for attempt in 0..3 {
        let (rss_kb, before) = read_status()?;
        let listed = count_entries(&task_path)?;
        let (_, after) = read_status()?;
        if before == listed && listed == after {
            return Ok(Resources {
                rss_kb,
                threads: listed,
                fds: count_entries(&directory.join("fd"))?,
            });
        }
        mismatch = format!("Threads before={before}, task entries={listed}, Threads after={after}");
        if attempt < 2 {
            std::thread::sleep(std::time::Duration::from_millis(2));
        }
    }
    Err(error(
        directory.display(),
        format!("thread readings disagree after 3 attempts: {mismatch}"),
    ))
}

#[cfg(any(target_os = "macos", test))]
pub fn command(program: &str, args: &[&str]) -> Result<String> {
    let context = format!("{program} {args:?}");
    let output = std::process::Command::new(program)
        .args(args)
        .output()
        .map_err(|e| error(&context, e))?;
    if !output.status.success() || !output.stderr.is_empty() {
        return Err(error(
            &context,
            format!(
                "{}; stderr={}",
                output.status,
                String::from_utf8_lossy(&output.stderr)
            ),
        ));
    }
    String::from_utf8(output.stdout).map_err(|e| error(context, e))
}
#[cfg(any(target_os = "macos", test))]
pub fn parse_ps_rss(text: &str) -> Result<u64> {
    positive(text.trim(), "ps RSS (KiB)")
}
#[cfg(any(target_os = "macos", test))]
pub fn parse_ps_threads(text: &str, pid: u32) -> Result<usize> {
    // Secondary thread rows omit USER, TT and COMMAND. PID retains its fixed
    // column, so read it by the header boundary rather than whitespace position.
    let mut lines = text.lines().filter(|line| !line.trim().is_empty());
    let header = lines.next().unwrap_or_default();
    let end = header
        .find("PID")
        .filter(|_| header.contains("STAT"))
        .map(|start| start + 3)
        .ok_or_else(|| error("ps threads", "missing PID/STAT header"))?;
    let mut count = 0;
    for line in lines {
        let prefix = line.get(..end).unwrap_or_default();
        let actual = prefix
            .split_ascii_whitespace()
            .last()
            .and_then(|n| n.parse::<u32>().ok());
        let fields: Vec<_> = line
            .get(end..)
            .unwrap_or_default()
            .split_ascii_whitespace()
            .collect();
        if actual != Some(pid) || fields.len() < 5 {
            return Err(error(
                format!("ps threads pid {pid}"),
                format!("malformed row {line:?}"),
            ));
        }
        count += 1;
    }
    if count == 0 {
        return Err(error(format!("ps threads pid {pid}"), "no thread rows"));
    }
    Ok(count)
}

pub fn sample_current() -> Result<Resources> {
    let pid = std::process::id();
    #[cfg(target_os = "linux")]
    {
        sample_proc(Path::new(&format!("/proc/{pid}")))
    }
    #[cfg(target_os = "macos")]
    {
        let pid = pid.to_string();
        Ok(Resources {
            rss_kb: parse_ps_rss(&command("/bin/ps", &["-o", "rss=", "-p", &pid])?)?,
            fds: count_entries(Path::new("/dev/fd"))?,
            threads: parse_ps_threads(
                &command("/bin/ps", &["-M", "-p", &pid])?,
                std::process::id(),
            )?,
        })
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        Err(error(
            format!("pid {pid}"),
            "unsupported resource sampling platform",
        ))
    }
}
