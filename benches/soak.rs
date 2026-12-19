//! Long-running leak check: `cargo bench --bench soak -- [--minutes N]` (default 2).
//!
//! Keeps the router busy the way a day of use does, compressed: short and long TCP
//! connections through DIRECT, UDP flows, a reload (a new router) every few seconds and DNS
//! cache flushes. Only 127.0.0.1 is used; no core is started and the system network is not
//! touched. Every few seconds it samples resident memory (KiB), open file descriptors,
//! threads and live tokio tasks (Linux from `/proc/<pid>`, macOS from `ps` and `/dev/fd`; see
//! `benches/soak/resource.rs`). At the end it compares the last quarter of the run with the
//! second quarter (after warm-up): growth beyond the limits is reported as a leak (exit 1).
//!
//! A sample that cannot be taken ends the run with exit 2 and a `sampling failed` line
//! instead of a success: samples printed before it stay in stderr, and a missing number
//! never becomes 0.
//!
//! For a 24–72 hour run: `cargo bench --bench soak -- --minutes 1440` and keep the output.
#[path = "soak/resource.rs"]
mod resource;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant};

use resource::Resources;
use sluice::config::Config;
use sluice::router::Router;
use sluice::rule::ConnInfo;
use sluice::udp::Packet;
use sluice::util::Target;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

const PROFILE: &str =
    "[Proxy]\nLocal = direct\n[Proxy Group]\nG = select, Local, DIRECT\n[Rule]\nDOMAIN-SUFFIX,example,G\nIP-CIDR,127.0.0.0/8,G,no-resolve\nFINAL,DIRECT\n";

#[derive(Clone, Copy, Debug, serde::Serialize)]
struct Sample {
    seconds: f64,
    rss_kb: u64,
    fds: usize,
    threads: usize,
    tasks: usize,
    connections: u64,
}

impl Sample {
    fn new(seconds: f64, resources: Resources, tasks: usize, connections: u64) -> Self {
        Self { seconds, rss_kb: resources.rss_kb, fds: resources.fds, threads: resources.threads, tasks, connections }
    }
}

async fn tcp_sink() -> u16 {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    tokio::spawn(async move {
        while let Ok((mut socket, _)) = listener.accept().await {
            tokio::spawn(async move {
                let mut buffer = [0u8; 16 * 1024];
                while let Ok(n) = socket.read(&mut buffer).await {
                    if n == 0 || socket.write_all(&buffer[..n]).await.is_err() {
                        break;
                    }
                }
            });
        }
    });
    port
}

async fn udp_echo() -> u16 {
    let socket = tokio::net::UdpSocket::bind("127.0.0.1:0").await.unwrap();
    let port = socket.local_addr().unwrap().port();
    tokio::spawn(async move {
        let mut buffer = [0u8; 2048];
        while let Ok((n, from)) = socket.recv_from(&mut buffer).await {
            let _ = socket.send_to(&buffer[..n], from).await;
        }
    });
    port
}

/// One TCP connection through the router: a few echoed exchanges, held for `hold`.
async fn tcp_round(router: Arc<Router>, port: u16, hold: Duration) -> anyhow::Result<()> {
    let target = Target::new("127.0.0.1", port);
    let ctx = ConnInfo::default();
    let decision = router.decide_with(&target, &ctx).await?;
    let mut stream = router.connect_decided(&decision, &target, &ctx).await?.ok_or_else(|| anyhow::anyhow!("rejected"))?;
    let mut buffer = [0u8; 4096];
    for _ in 0..4 {
        stream.write_all(&[9u8; 4096]).await?;
        stream.read_exact(&mut buffer).await?;
    }
    tokio::time::sleep(hold).await;
    stream.shutdown().await?;
    Ok(())
}

async fn udp_round(router: Arc<Router>, port: u16) -> anyhow::Result<()> {
    let target = Target::new("127.0.0.1", port);
    let mut pipe = router.open_udp("DIRECT", &target).await?;
    for _ in 0..3 {
        pipe.tx.send(Packet { addr: target.clone(), data: vec![1u8; 512] }).await?;
        tokio::time::timeout(Duration::from_secs(2), pipe.rx.recv()).await?.ok_or_else(|| anyhow::anyhow!("closed"))?;
    }
    Ok(())
}

fn median(values: impl Iterator<Item = f64>) -> f64 {
    let mut v: Vec<f64> = values.collect();
    v.sort_by(|a, b| a.partial_cmp(b).unwrap());
    v.get(v.len() / 2).copied().unwrap_or(0.0)
}

fn main() {
    let args: Vec<String> = std::env::args().collect();
    let minutes: f64 = args.iter().position(|a| a == "--minutes").and_then(|i| args.get(i + 1)).and_then(|v| v.parse().ok()).unwrap_or(2.0);
    let total = Duration::from_secs_f64(minutes * 60.0);
    sluice::sysnet::raise_fd_limit();
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let (samples, failures): (Vec<Sample>, u64) = runtime.block_on(async move {
        let (tcp_port, udp_port) = (tcp_sink().await, udp_echo().await);
        let router = Arc::new(parking_lot::RwLock::new(Arc::new(Router::new(&Config::parse(PROFILE).unwrap()).unwrap())));
        let done = Arc::new(AtomicU64::new(0));
        let failures = Arc::new(AtomicU64::new(0));
        let started = Instant::now();
        // Load: 40 workers, each opening connections one after another; some are held.
        for worker in 0..40u64 {
            let (router, done, failures) = (router.clone(), done.clone(), failures.clone());
            tokio::spawn(async move {
                let mut round = 0u64;
                loop {
                    let current = router.read().clone();
                    let hold = Duration::from_millis(if (worker + round).is_multiple_of(10) { 2000 } else { 20 });
                    let result = if round % 5 == 4 { udp_round(current, udp_port).await } else { tcp_round(current, tcp_port, hold).await };
                    if result.is_err() {
                        failures.fetch_add(1, Ordering::Relaxed);
                    }
                    done.fetch_add(1, Ordering::Relaxed);
                    round += 1;
                }
            });
        }
        // Reloads and DNS flushes.
        {
            let router = router.clone();
            tokio::spawn(async move {
                loop {
                    tokio::time::sleep(Duration::from_secs(3)).await;
                    *router.write() = Arc::new(Router::new(&Config::parse(PROFILE).unwrap()).unwrap());
                    sluice::dns::flush_cache();
                }
            });
        }
        let mut samples = Vec::new();
        let interval = Duration::from_secs_f64((total.as_secs_f64() / 40.0).clamp(2.0, 300.0));
        let sample = |samples: &mut Vec<Sample>| match resource::sample_current() {
            Ok(resources) => {
                samples.push(Sample::new(
                    started.elapsed().as_secs_f64(),
                    resources,
                    tokio::runtime::Handle::current().metrics().num_alive_tasks(),
                    done.load(Ordering::Relaxed),
                ));
                eprintln!("{}", serde_json::to_string(&samples[samples.len() - 1]).unwrap());
            }
            // Samples already printed stay in stderr as the evidence of how far the run got.
            Err(e) => {
                eprintln!("sampling failed: {e}");
                std::process::exit(2);
            }
        };
        while started.elapsed() < total {
            tokio::time::sleep(interval).await;
            sample(&mut samples);
        }
        let failures = failures.load(Ordering::Relaxed);
        (samples, failures)
    });
    let quarter = (samples.len() / 4).max(1);
    let early = &samples[quarter..(2 * quarter).min(samples.len())];
    let late = &samples[samples.len().saturating_sub(quarter)..];
    let growth = |f: fn(&Sample) -> f64| (median(early.iter().map(f)), median(late.iter().map(f)));
    let (rss0, rss1) = growth(|s| s.rss_kb as f64);
    let (fd0, fd1) = growth(|s| s.fds as f64);
    let (th0, th1) = growth(|s| s.threads as f64);
    let (tk0, tk1) = growth(|s| s.tasks as f64);
    let connections = samples.last().map_or(0, |s| s.connections);
    // Limits: memory may settle a little higher (allocator, caches); handles must not creep.
    let leaks: Vec<String> = [
        (rss1 > rss0 * 1.25 + 4096.0).then(|| format!("memory {rss0:.0} → {rss1:.0} KB")),
        (fd1 > fd0 + 20.0).then(|| format!("file descriptors {fd0} → {fd1}")),
        (th1 > th0 + 8.0).then(|| format!("threads {th0} → {th1}")),
        (tk1 > tk0 + 100.0).then(|| format!("tasks {tk0} → {tk1}")),
    ]
    .into_iter()
    .flatten()
    .collect();
    println!(
        "{}",
        serde_json::to_string_pretty(&serde_json::json!({
            "minutes": minutes, "connections": connections, "failures": failures,
            "rss_kb": [rss0, rss1], "fds": [fd0, fd1], "threads": [th0, th1], "tasks": [tk0, tk1], "leaks": leaks,
        }))
        .unwrap()
    );
    if !leaks.is_empty() || failures * 100 > connections.max(1) {
        std::process::exit(1);
    }
}
