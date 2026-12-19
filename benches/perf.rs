//! Performance baseline: `cargo bench --bench perf` (add `-- --quick` for a short run).
//!
//! Measures, without touching the network beyond 127.0.0.1 and without starting a core:
//! - `load_ms`: parse and build a large profile (20k domain rules, 3k CIDRs, 300 nodes)
//! - `decide_per_sec`: routing decisions per second on that profile
//! - `ss_aes128gcm_mbps` / `ss_chacha20_mbps`: Shadowsocks AEAD encrypt + decrypt
//! - `direct_relay_mbps`: bytes through a DIRECT connection opened by the router
//! - `memory_per_conn_kb`: resident memory per open DIRECT connection (2,000 held open)
//!
//! Prints one JSON object. `scripts/perf-check.py` compares it with a saved baseline.
use std::time::{Duration, Instant};

use sluice::config::Config;
use sluice::router::Router;
use sluice::rule::ConnInfo;
use sluice::util::Target;
use tokio::io::{AsyncReadExt, AsyncWriteExt};

fn profile() -> String {
    let mut text = String::from("[Proxy]\n");
    for i in 0..300 {
        text.push_str(&format!("N{i} = ss, n{i}.example, 8388, encrypt-method=aes-128-gcm, password=pw{i}\n"));
    }
    text.push_str("[Proxy Group]\n");
    for g in 0..50 {
        let members: Vec<String> = (0..20).map(|i| format!("N{}", (g * 7 + i) % 300)).collect();
        text.push_str(&format!("G{g} = select, {}\n", members.join(", ")));
    }
    text.push_str("[Rule]\n");
    for i in 0..20_000 {
        text.push_str(&format!("DOMAIN-SUFFIX,site{i}.example,G{}\n", i % 50));
    }
    for i in 0..500 {
        text.push_str(&format!("DOMAIN-KEYWORD,kw{i}x,G{}\n", i % 50));
    }
    for i in 0..3_000u32 {
        let (a, b) = ((i >> 8) as u8, (i & 0xff) as u8);
        text.push_str(&format!("IP-CIDR,10.{a}.{b}.0/24,G{},no-resolve\n", i % 50));
    }
    text.push_str("FINAL,DIRECT\n");
    text
}

fn median(mut values: Vec<f64>) -> f64 {
    values.sort_by(|a, b| a.partial_cmp(b).unwrap());
    values[values.len() / 2]
}

fn load_ms(text: &str, rounds: usize) -> f64 {
    median(
        (0..rounds)
            .map(|_| {
                let started = Instant::now();
                let cfg = Config::parse(text).unwrap();
                let router = Router::new(&cfg).unwrap();
                std::hint::black_box(&router);
                started.elapsed().as_secs_f64() * 1000.0
            })
            .collect(),
    )
}

async fn decide_per_sec(router: &Router, count: usize) -> f64 {
    let targets: Vec<Target> = (0..count)
        .map(|i| match i % 4 {
            0 => Target::new(&format!("www.site{}.example", (i * 7919) % 20_000), 443),
            1 => Target::new(&format!("a.kw{}x.test", i % 500), 443),
            2 => Target::new(&format!("10.{}.{}.9", (i % 3000) >> 8, (i % 3000) & 0xff), 443),
            _ => Target::new(&format!("nomatch{i}.invalid"), 443),
        })
        .collect();
    let ctx = ConnInfo::default();
    let started = Instant::now();
    for target in &targets {
        std::hint::black_box(router.decide_with(target, &ctx).await.unwrap());
    }
    count as f64 / started.elapsed().as_secs_f64()
}

async fn aead_mbps(method: &str, bytes: usize) -> f64 {
    let method = sluice::proxy::ss::Method::parse(method).unwrap();
    let key = sluice::proxy::ss::evp_bytes_to_key(b"benchmark", if matches!(method, sluice::proxy::ss::Method::Aes128Gcm) { 16 } else { 32 });
    let (mut plain_in, plain_reader) = tokio::io::duplex(256 * 1024);
    let (cipher_writer, cipher_reader) = tokio::io::duplex(256 * 1024);
    let (plain_writer, mut plain_out) = tokio::io::duplex(256 * 1024);
    let started = Instant::now();
    let k1 = key.clone();
    let encrypt = tokio::spawn(async move { sluice::proxy::ss::encrypt_loop(method, &k1, Vec::new(), plain_reader, cipher_writer).await });
    let decrypt = tokio::spawn(async move { sluice::proxy::ss::decrypt_loop(method, &key, cipher_reader, plain_writer).await });
    let writer = tokio::spawn(async move {
        let chunk = vec![7u8; 64 * 1024];
        let mut left = bytes;
        while left > 0 {
            let n = left.min(chunk.len());
            plain_in.write_all(&chunk[..n]).await.unwrap();
            left -= n;
        }
        plain_in.shutdown().await.unwrap();
    });
    let mut buffer = vec![0u8; 64 * 1024];
    let mut seen = 0;
    while seen < bytes {
        let n = plain_out.read(&mut buffer).await.unwrap();
        if n == 0 {
            break;
        }
        seen += n;
    }
    assert_eq!(seen, bytes, "every byte comes back");
    let elapsed = started.elapsed().as_secs_f64();
    writer.await.unwrap();
    let _ = encrypt.await;
    let _ = decrypt.await;
    bytes as f64 / elapsed / 1_000_000.0
}

async fn sink() -> (u16, tokio::task::JoinHandle<()>) {
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
    let port = listener.local_addr().unwrap().port();
    let task = tokio::spawn(async move {
        loop {
            let Ok((mut socket, _)) = listener.accept().await else { break };
            tokio::spawn(async move {
                let mut buffer = vec![0u8; 256 * 1024];
                while let Ok(n) = socket.read(&mut buffer).await {
                    if n == 0 {
                        break;
                    }
                }
            });
        }
    });
    (port, task)
}

async fn direct_relay_mbps(router: &Router, bytes: usize) -> f64 {
    let (port, server) = sink().await;
    let target = Target::new("127.0.0.1", port);
    let ctx = ConnInfo::default();
    let decision = router.decide_with(&target, &ctx).await.unwrap();
    let mut stream = router.connect_decided(&decision, &target, &ctx).await.unwrap().expect("DIRECT connects");
    let chunk = vec![1u8; 256 * 1024];
    let started = Instant::now();
    let mut left = bytes;
    while left > 0 {
        let n = left.min(chunk.len());
        stream.write_all(&chunk[..n]).await.unwrap();
        left -= n;
    }
    stream.shutdown().await.unwrap();
    let elapsed = started.elapsed().as_secs_f64();
    server.abort();
    bytes as f64 / elapsed / 1_000_000.0
}

fn resident_kb() -> f64 {
    let out = std::process::Command::new("/bin/ps").args(["-o", "rss=", "-p", &std::process::id().to_string()]).output().unwrap();
    String::from_utf8_lossy(&out.stdout).trim().parse().unwrap_or(0.0)
}

async fn memory_per_conn_kb(router: &Router, count: usize) -> f64 {
    let (port, server) = sink().await;
    let target = Target::new("127.0.0.1", port);
    let ctx = ConnInfo::default();
    let decision = router.decide_with(&target, &ctx).await.unwrap();
    // One connection first, so allocator and runtime warm-up is not counted.
    let warm = router.connect_decided(&decision, &target, &ctx).await.unwrap();
    tokio::time::sleep(Duration::from_millis(200)).await;
    let before = resident_kb();
    let mut held = Vec::with_capacity(count);
    for _ in 0..count {
        held.push(router.connect_decided(&decision, &target, &ctx).await.unwrap());
    }
    tokio::time::sleep(Duration::from_millis(500)).await;
    let after = resident_kb();
    drop(held);
    drop(warm);
    server.abort();
    // Both ends of each connection live in this process; the sink's share is small and
    // the same from run to run, so the figure is comparable between runs.
    (after - before) / count as f64
}

type TargetMaker = Box<dyn Fn(usize) -> Target>;

/// Decisions per second for each kind of target, to see where the time goes.
async fn decide_breakdown(router: &Router) -> serde_json::Value {
    let ctx = ConnInfo::default();
    let kinds: [(&str, TargetMaker); 4] = [
        ("suffix", Box::new(|i| Target::new(&format!("www.site{}.example", (i * 7919) % 20_000), 443))),
        ("keyword", Box::new(|i| Target::new(&format!("a.kw{}x.test", i % 500), 443))),
        ("cidr", Box::new(|i| Target::new(&format!("10.{}.{}.9", (i % 3000) >> 8, (i % 3000) & 0xff), 443))),
        ("none", Box::new(|i| Target::new(&format!("nomatch{i}.invalid"), 443))),
    ];
    let mut out = serde_json::Map::new();
    for (name, make) in kinds {
        let targets: Vec<Target> = (0..2000).map(make).collect();
        let started = Instant::now();
        for t in &targets {
            std::hint::black_box(router.decide_with(t, &ctx).await.unwrap());
        }
        out.insert(name.into(), (2000.0 / started.elapsed().as_secs_f64()).into());
    }
    out.into()
}

fn main() {
    let quick = std::env::args().any(|a| a == "--quick");
    sluice::sysnet::raise_fd_limit();
    let runtime = tokio::runtime::Builder::new_multi_thread().enable_all().build().unwrap();
    let text = profile();
    let load = load_ms(&text, if quick { 1 } else { 5 });
    let cfg = Config::parse(&text).unwrap();
    let router = Router::new(&cfg).unwrap();
    let direct = Router::new(&Config::parse("[Rule]\nFINAL,DIRECT\n").unwrap()).unwrap();
    let mb = if quick { 64 } else { 512 } * 1024 * 1024;
    let result = runtime.block_on(async {
        serde_json::json!({
            "load_ms": load,
            "decide_per_sec": decide_per_sec(&router, if quick { 20_000 } else { 200_000 }).await,
            "decide_by_kind": decide_breakdown(&router).await,
            "ss_aes128gcm_mbps": aead_mbps("aes-128-gcm", mb).await,
            "ss_chacha20_mbps": aead_mbps("chacha20-ietf-poly1305", mb).await,
            "direct_relay_mbps": direct_relay_mbps(&direct, mb).await,
            "memory_per_conn_kb": memory_per_conn_kb(&direct, if quick { 500 } else { 2_000 }).await,
        })
    });
    println!("{}", serde_json::to_string_pretty(&result).unwrap());
}
