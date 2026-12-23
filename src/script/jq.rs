//! jq filters for `[Body Rewrite]`, run by the script worker process and nowhere else.
//!
//! A filter comes from a module and its input from a server, and the interpreter can be neither
//! interrupted nor held to an amount of memory: `def f: 1 + f; f` overflows the stack, which ends
//! the process it runs in. So the kernel only checks a filter's syntax, and [`watch`] ends a worker
//! that takes too long or too much; the kernel starts another and leaves the body as it was.
use super::*;
use jaq_core::load::{Arena, File, Loader};
use jaq_core::{data::JustLut, unwrap_valr, Compiler, Ctx, Vars};
use jaq_json::{read, Val};
use parking_lot::Mutex;
use std::collections::HashSet;

pub(super) const KIND: &str = "jq";
/// The longest filter read. Its nesting is what the parser recurses on.
const MAX_FILTER: usize = 8 * 1024;
/// Enough for a filter of `MAX_FILTER` opening brackets in a debug build.
const STACK: usize = 256 << 20;
/// JSON nested deeper than this is left alone: reading it recurses.
const MAX_DEPTH: usize = 512;
const LIMIT: Duration = Duration::from_secs(1);
const MAX_OUTPUT: usize = 16 << 20;
const MAX_MEMORY: u64 = 512 << 20;

type Filter = jaq_core::compile::Filter<jaq_core::Native<JustLut<Val>>>;

fn compile(code: &str) -> Result<Filter> {
    let defs = jaq_core::defs().chain(jaq_std::defs()).chain(jaq_json::defs());
    let funs = jaq_core::funs().chain(jaq_std::funs()).chain(jaq_json::funs());
    let arena = Arena::default();
    let modules = Loader::new(defs).load(&arena, File { code, path: () }).map_err(|_| anyhow!("jq syntax error in {code:?}"))?;
    Compiler::default().with_funs(funs).compile(modules).map_err(|errors| {
        let names: Vec<_> = errors.iter().flat_map(|(_, undefined)| undefined.iter().map(|(name, _)| *name)).collect();
        anyhow!("jq does not know {}", names.join(", "))
    })
}

/// Runs `work` where the deepest filter fits. The kernel's check and the worker both do: a filter the
/// check let through would otherwise end the worker at every body.
fn with_stack<T: Send>(work: impl FnOnce() -> Result<T> + Send) -> Result<T> {
    std::thread::scope(|scope| {
        let thread = std::thread::Builder::new().stack_size(STACK).spawn_scoped(scope, work)?;
        thread.join().map_err(|_| anyhow!("jq filter cannot be read"))?
    })
}

/// Whether `code` is a filter that can run. The same ones are asked about on every reload.
pub fn check(code: &str) -> Result<()> {
    static GOOD: Mutex<Option<HashSet<String>>> = Mutex::new(None);
    anyhow::ensure!(!code.trim().is_empty(), "jq needs a filter");
    anyhow::ensure!(code.len() <= MAX_FILTER, "jq filter exceeds {MAX_FILTER} bytes");
    if GOOD.lock().as_ref().is_some_and(|good| good.contains(code)) {
        return Ok(());
    }
    with_stack(|| compile(code).map(drop))?;
    let mut good = GOOD.lock();
    let good = good.get_or_insert_default();
    if good.len() >= 1024 {
        good.clear();
    }
    good.insert(code.to_string());
    Ok(())
}

fn depth(json: &str) -> usize {
    let (mut depth, mut deepest, mut quoted, mut escaped) = (0usize, 0, false, false);
    for byte in json.bytes() {
        match byte {
            _ if escaped => escaped = false,
            b'\\' if quoted => escaped = true,
            b'"' => quoted = !quoted,
            b'[' | b'{' if !quoted => {
                depth += 1;
                deepest = deepest.max(depth);
            }
            b']' | b'}' if !quoted => depth = depth.saturating_sub(1),
            _ => {}
        }
    }
    deepest
}

/// The filter's results, one a line; `None` when there are none.
fn apply(code: &str, body: &str) -> Result<Option<String>> {
    anyhow::ensure!(depth(body) <= MAX_DEPTH, "JSON nested deeper than {MAX_DEPTH}");
    let input = read::parse_single(body.as_bytes()).map_err(|_| anyhow!("the body is not JSON"))?;
    let filter = compile(code)?;
    let ctx = Ctx::<JustLut<Val>>::new(&filter.lut, Vars::new([]));
    let mut out: Option<String> = None;
    for value in filter.id.run((ctx, input)).map(unwrap_valr) {
        let value = value.map_err(|error| anyhow!("{error}"))?.to_string();
        match &mut out {
            None => out = Some(value),
            Some(out) => {
                out.push('\n');
                out.push_str(&value);
            }
        }
        anyhow::ensure!(out.as_ref().is_some_and(|out| out.len() <= MAX_OUTPUT), "the result exceeds {} MiB", MAX_OUTPUT >> 20);
    }
    Ok(out)
}

/// Unix milliseconds by which the filter under way has to be done; 0 while there is none.
static DEADLINE: std::sync::atomic::AtomicU64 = std::sync::atomic::AtomicU64::new(0);

/// Ends this process when a filter runs past its time or its memory. Only for a worker.
pub(super) fn watch() {
    use std::sync::atomic::Ordering;
    std::thread::spawn(|| loop {
        std::thread::sleep(Duration::from_millis(10));
        let deadline = DEADLINE.load(Ordering::Relaxed);
        if deadline != 0 && (crate::live::now_ms() > deadline || peak_memory() > MAX_MEMORY) {
            std::process::exit(4);
        }
    });
}

fn peak_memory() -> u64 {
    let mut usage = std::mem::MaybeUninit::<libc::rusage>::zeroed();
    let peak = unsafe {
        libc::getrusage(libc::RUSAGE_SELF, usage.as_mut_ptr());
        usage.assume_init().ru_maxrss as u64
    };
    // Bytes on macOS, KiB elsewhere.
    if cfg!(target_os = "macos") {
        peak
    } else {
        peak << 10
    }
}

/// Runs one filter in the worker.
pub(super) fn serve(job: &WorkerJob) -> Output {
    use std::sync::atomic::Ordering;
    let started = Instant::now();
    DEADLINE.store(crate::live::now_ms() + job.limit_ms, Ordering::Relaxed);
    let result = with_stack(|| apply(job.source.as_deref().unwrap_or_default(), job.globals["body"].as_str().unwrap_or_default()));
    DEADLINE.store(0, Ordering::Relaxed);
    let (body, error) = match result {
        Ok(body) => (body, None),
        Err(error) => (None, Some(format!("{error:#}"))),
    };
    Output {
        value: json!({ "body": body }),
        run: ScriptRun {
            name: job.name.clone(),
            kind: job.kind.clone(),
            time_ms: crate::live::now_ms(),
            ms: started.elapsed().as_millis() as u64,
            outcome: if error.is_some() { "error" } else { "done" }.into(),
            error,
            ..Default::default()
        },
    }
}

impl ScriptHost {
    /// `body` after `filter`; `None` when the filter gives nothing. The scripts' own switch does not
    /// apply: this is a rewrite.
    pub async fn jq(&self, filter: &str, body: &str) -> Result<Option<String>> {
        let mut job = ScriptConfig::parse("jq = type=http-response, script-path=jq, pattern=.")?;
        job.kind = KIND.into();
        job.source = Some(filter.into());
        job.timeout = LIMIT.as_secs_f64();
        let output = self.submit(&job, json!({ "body": body }), None).await;
        match output.run.error {
            Some(error) => Err(anyhow!("{error}")),
            None => Ok(output.value["body"].as_str().map(String::from)),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn filters_change_json_and_keep_its_numbers_and_order() {
        for (filter, body, expected) in [
            (r#".headers |= with_entries(select(.key | test("^X-") | not))"#, r#"{"headers":{"X-A":1,"b":2}}"#, Some(r#"{"headers":{"b":2}}"#)),
            (
                "del(.a[] | select(.ad))",
                r#"{"z":12345678901234567890123,"a":[{"ad":true},{"n":1.10}]}"#,
                Some(r#"{"z":12345678901234567890123,"a":[{"n":1.10}]}"#),
            ),
            ("empty", "{}", None),
            (".[]", "[1,2]", Some("1\n2")),
        ] {
            assert_eq!(apply(filter, body).unwrap().as_deref(), expected, "{filter}");
        }
        assert!(apply(".", "<html>").unwrap_err().to_string().contains("not JSON"));
        assert!(apply(".", &"[".repeat(100_000)).is_err());
        assert_eq!(depth(r#"{"a":"[[[\"[","b":[]}"#), 2);
        assert!(apply(".a.b", "[1]").is_err());
    }

    #[test]
    fn a_filter_is_checked_without_ending_the_kernel() {
        check(".a").unwrap();
        check(".a").unwrap();
        for bad in ["", ".a |", "nothing_like_it(.)"] {
            assert!(check(bad).is_err(), "{bad:?}");
        }
        for nest in ["(", "[", "{a:", "-", "try ", "if ", ".[", "\"\\(", "def f: ", "reduce ", ". as [", "1+"] {
            let _ = check(&nest.repeat(MAX_FILTER / nest.len()));
        }
        assert!(check(&format!("{}.{}", "(".repeat(4000), ")".repeat(4000))).is_ok());
        assert!(check(&" ".repeat(MAX_FILTER + 1)).is_err());
    }

    /// The worker as the kernel starts it: this test binary cannot be one, so the built `sluice` is.
    #[tokio::test]
    async fn without_a_worker_the_body_stays() {
        let host = ScriptHost::new(&crate::config::Config::default());
        assert!(host.jq(".", "{}").await.unwrap_err().to_string().contains("worker"));
    }
}
