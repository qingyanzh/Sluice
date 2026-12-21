//! HTTPS records for guarded fake-IP clients. Never hand out a real address or an
//! alternate target whose connection could lose the original guard (RFC 9460/9848).
use super::*;
use base64::Engine;

#[cfg(test)]
pub(crate) type Probe = Arc<dyn Fn(&str, &[u8]) -> Result<Vec<u8>> + Send + Sync>;

#[derive(Clone, Debug)]
struct Record {
    priority: u16,
    ttl: u32,
    params: Vec<u8>,
}
#[derive(Default)]
pub(crate) struct Cache(Mutex<HashMap<(String, String), Cached>>);
struct Cached {
    epoch: u64,
    at: Instant,
    asleep: Duration,
    records: Vec<Record>,
    ttl: u32,
}
impl Cached {
    fn age(&self) -> Duration {
        self.at.elapsed() + crate::netstate::asleep_so_far().saturating_sub(self.asleep)
    }
}
impl Cache {
    pub(crate) fn clear(&self) {
        self.0.lock().clear();
    }
}

/// DNS names with bounded, backward-only compression, and their uncompressed wire end.
fn name(wire: &[u8], start: usize) -> Result<(String, usize)> {
    let (mut pos, mut end, mut size) = (start, None, 0);
    let mut labels = Vec::new();
    for _ in 0..128 {
        let len = *wire.get(pos).ok_or_else(|| anyhow!("truncated DNS name"))?;
        if len & 0xc0 == 0xc0 {
            let next = *wire.get(pos + 1).ok_or_else(|| anyhow!("truncated DNS pointer"))?;
            let pointer = ((len as usize & 0x3f) << 8) | next as usize;
            if pointer >= pos {
                bail!("forward or cyclic DNS compression");
            }
            end.get_or_insert(pos + 2);
            pos = pointer;
            continue;
        }
        if len > 63 {
            bail!("invalid DNS label");
        }
        pos += 1;
        if len == 0 {
            return Ok((labels.join("."), end.unwrap_or(pos)));
        }
        let label = wire.get(pos..pos + len as usize).ok_or_else(|| anyhow!("truncated DNS label"))?;
        size += label.len() + 1;
        if size > 253 || !label.iter().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_')) {
            bail!("invalid DNS name");
        }
        labels.push(std::str::from_utf8(label)?.to_ascii_lowercase());
        pos += len as usize;
    }
    bail!("DNS compression limit")
}

fn records(wire: &[u8], query: &[u8], q: &Question) -> Result<Vec<Record>> {
    if wire.len() > 65535 || wire.len() < 12 || wire[2] & 0xfa != 0x80 || wire[3] & 0x0f != 0 || query.get(..2) != wire.get(..2) || !same_question(query, wire)
    {
        bail!("invalid HTTPS DNS response");
    }
    let mut pos = question_end(wire).ok_or_else(|| anyhow!("invalid HTTPS question"))?;
    let mut out = Vec::new();
    for _ in 0..be16(wire, 6).unwrap_or(0) {
        let (owner, next) = name(wire, pos)?;
        pos = next;
        let kind = be16(wire, pos).ok_or_else(|| anyhow!("truncated HTTPS record"))?;
        let class = be16(wire, pos + 2).ok_or_else(|| anyhow!("truncated HTTPS class"))?;
        let ttl = wire.get(pos + 4..pos + 8).map(|b| u32::from_be_bytes(b.try_into().unwrap())).ok_or_else(|| anyhow!("truncated HTTPS TTL"))?;
        let len = be16(wire, pos + 8).ok_or_else(|| anyhow!("truncated HTTPS length"))? as usize;
        pos += 10;
        let end = pos.checked_add(len).filter(|end| *end <= wire.len()).ok_or_else(|| anyhow!("truncated HTTPS data"))?;
        if kind != 65 || class != 1 || !owner.eq_ignore_ascii_case(&q.name) {
            pos = end;
            continue;
        }
        let priority = be16(wire, pos).ok_or_else(|| anyhow!("truncated HTTPS priority"))?;
        if priority == 0 {
            pos = end;
            continue;
        } // AliasMode needs a separate target identity.
        let (target, mut param) = name(wire, pos + 2)?;
        if param > end || (!target.is_empty() && !target.eq_ignore_ascii_case(&q.name)) {
            pos = end;
            continue;
        }
        // SVCB TargetName may not be compressed, even if a DNS decoder can read it.
        if wire[pos + 2..param].iter().any(|b| b & 0xc0 == 0xc0) {
            bail!("compressed HTTPS target");
        }
        let mut params = Vec::new();
        let mut previous = None;
        let mut mandatory = Vec::new();
        let mut keys = Vec::new();
        while param < end {
            let key = be16(wire, param).ok_or_else(|| anyhow!("truncated HTTPS key"))?;
            let length = be16(wire, param + 2).ok_or_else(|| anyhow!("truncated HTTPS value"))? as usize;
            let value_end = (param + 4).checked_add(length).filter(|p| *p <= end).ok_or_else(|| anyhow!("truncated HTTPS value"))?;
            if previous.is_some_and(|last| key <= last) {
                bail!("unordered HTTPS keys");
            }
            previous = Some(key);
            let value = &wire[param + 4..value_end];
            match key {
                1 => {
                    if value.is_empty() {
                        bail!("empty HTTPS ALPN");
                    }
                    let mut at = 0;
                    while at < value.len() {
                        let len = value[at] as usize;
                        if len == 0 || at + 1 + len > value.len() {
                            bail!("invalid HTTPS ALPN");
                        }
                        at += 1 + len;
                    }
                }
                2 if !value.is_empty() => bail!("invalid no-default-alpn"),
                3 if value.len() != 2 || value == [0, 0] => bail!("invalid HTTPS port"),
                4 if value.is_empty() || !value.len().is_multiple_of(4) => bail!("invalid IPv4 hints"),
                6 if value.is_empty() || !value.len().is_multiple_of(16) => bail!("invalid IPv6 hints"),
                _ => {}
            }
            if key == 0 {
                if value.is_empty() || !value.len().is_multiple_of(2) {
                    bail!("invalid mandatory keys");
                }
                mandatory = value.as_chunks::<2>().0.iter().map(|b| u16::from_be_bytes([b[0], b[1]])).collect();
                if mandatory.contains(&0) || mandatory.windows(2).any(|p| p[0] >= p[1]) {
                    bail!("invalid mandatory order");
                }
            }
            if matches!(key, 0 | 1 | 2 | 3 | 5) {
                // Only parameters with known, name-preserving semantics.
                params.extend_from_slice(&wire[param..value_end]);
                keys.push(key);
            }
            param = value_end;
        }
        if keys.contains(&2) && !keys.contains(&1) {
            bail!("no-default-alpn without ALPN");
        }
        if mandatory.iter().all(|key| keys.contains(key)) {
            out.push(Record { priority, ttl: ttl.min(300), params });
        }
        pos = end;
    }
    Ok(out)
}

fn response(query: &[u8], q: &Question, records: &[Record], age: u32) -> Vec<u8> {
    let mut wire = build_response(query, q, &[], FAKE_TTL);
    wire[6..8].copy_from_slice(&(records.len() as u16).to_be_bytes());
    for record in records {
        wire.extend_from_slice(&[0xc0, 0x0c, 0, 65, 0, 1]);
        wire.extend_from_slice(&record.ttl.saturating_sub(age).to_be_bytes());
        wire.extend_from_slice(&((record.params.len() + 3) as u16).to_be_bytes());
        wire.extend_from_slice(&record.priority.to_be_bytes());
        wire.push(0); // Original owner.
        wire.extend_from_slice(&record.params);
    }
    wire
}

/// A bounded wire-format DoH query through exactly one already selected proxy. No DNS
/// rules, system resolver, scripts, ECS, raw upstream fallback or proxy selection here.
async fn fetch(router: &crate::router::Router, node: &str, family: crate::guard::ExitFamily, query: &[u8]) -> Result<Vec<u8>> {
    #[cfg(test)]
    if let Some(probe) = &router.guard().https_probe {
        return probe(node, query);
    }
    let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(query);
    Ok(router.remote_dns(node, family, &format!("dns={encoded}"), true).await?.to_vec())
}

pub(super) async fn answer(router: &crate::router::Router, query: &[u8], q: &Question) -> Result<Vec<u8>> {
    if router.mitm().is_some_and(|mitm| mitm.matches(&q.name, 443)) {
        bail!("HTTPS decryption requires a visible ClientHello");
    }
    let guard = router.guard();
    let epoch = guard.network_epoch();
    // Resolve the original service's route, never the resolver host's route.
    let target = Target::new(&q.name, 443);
    let decision = router.decide_with(&target, &crate::rule::ConnInfo::default()).await?;
    if decision.guard.is_none() || !router.is_proxy(&decision.outbound) {
        bail!("no verified proxy for HTTPS query");
    }
    let node = &decision.outbound;
    let key = (node.clone(), q.name.to_ascii_lowercase());
    {
        let current = guard.network_generation();
        if *current != epoch || !guard.allows(decision.guard.unwrap(), node) {
            bail!("verified exit changed before HTTPS cache lookup");
        }
        let cache = guard.https_cache.0.lock();
        if let Some(entry) = cache.get(&key).filter(|e| e.epoch == epoch && e.age().as_secs() < e.ttl as u64) {
            return Ok(response(query, q, &entry.records, entry.age().as_secs() as u32));
        }
    }
    let (_, clean_query) = build_query(&q.name, 65)?;
    let family = match router.exit_family(&decision) {
        crate::guard::ExitFamily::Any => {
            if guard.exit(decision.guard.unwrap(), node).is_some_and(|e| e.ips.first().is_some_and(IpAddr::is_ipv6)) {
                crate::guard::ExitFamily::V6
            } else {
                crate::guard::ExitFamily::V4
            }
        }
        family => family,
    };
    let wire = fetch(router, node, family, &clean_query).await?;
    let decoded = records(&wire, &clean_query, q)?;
    let current = guard.network_generation();
    if *current != epoch || !guard.allows(decision.guard.unwrap(), node) {
        bail!("network or verified exit changed during HTTPS lookup");
    }
    let ttl = decoded.iter().map(|r| r.ttl).min().unwrap_or(1);
    let result = response(query, q, &decoded, 0);
    let mut cache = guard.https_cache.0.lock();
    if cache.len() >= 1024 {
        cache.retain(|_, v| v.epoch == epoch && v.age().as_secs() < v.ttl as u64);
    }
    if cache.len() >= 1024 {
        // Still full: the oldest eighth goes, not every answer at once.
        let mut by_age: Vec<_> = cache.iter().map(|(k, v)| (v.at, k.clone())).collect();
        by_age.sort_unstable_by_key(|entry| entry.0);
        for (_, old) in by_age.into_iter().take(1024 / 8) {
            cache.remove(&old);
        }
    }
    if ttl > 0 {
        cache.insert(key, Cached { epoch, at: Instant::now(), asleep: crate::netstate::asleep_so_far(), records: decoded, ttl });
    }
    Ok(result)
}

#[cfg(test)]
mod tests {
    use super::*;
    fn fixture(priority: u16, target: &[u8], params: &[(u16, &[u8])]) -> (Vec<u8>, Vec<u8>) {
        let (_, query) = build_query("private.example", 65).unwrap();
        let q = parse_question(&query).unwrap();
        let mut wire = build_response(&query, &q, &[], 0);
        let mut data = priority.to_be_bytes().to_vec();
        data.extend_from_slice(target);
        for (key, value) in params {
            data.extend_from_slice(&key.to_be_bytes());
            data.extend_from_slice(&(value.len() as u16).to_be_bytes());
            data.extend_from_slice(value);
        }
        wire[6..8].copy_from_slice(&1u16.to_be_bytes());
        wire.extend_from_slice(&[0xc0, 12, 0, 65, 0, 1]);
        wire.extend_from_slice(&60u32.to_be_bytes());
        wire.extend_from_slice(&(data.len() as u16).to_be_bytes());
        wire.extend(data);
        (query, wire)
    }
    #[test]
    fn ech_is_retained_without_real_address_hints_or_changed_identity() {
        let ech = b"opaque ECHConfigList";
        let (query, wire) = fixture(1, &[0], &[(1, b"\x02h2"), (4, &[203, 0, 113, 9]), (5, ech), (6, &[0; 16])]);
        let q = parse_question(&query).unwrap();
        let decoded = records(&wire, &query, &q).unwrap();
        assert_eq!(decoded.len(), 1);
        let rebuilt = response(&query, &q, &decoded, 3);
        assert!(rebuilt.windows(ech.len()).any(|v| v == ech));
        assert!(!rebuilt.windows(4).any(|v| v == [203, 0, 113, 9]));
        assert!(same_question(&query, &rebuilt));
        let again = records(&rebuilt, &query, &q).unwrap();
        assert_eq!(again[0].ttl, 57);
        assert_eq!(decoded[0].params, again[0].params);
    }
    #[test]
    fn aliases_cross_domain_targets_and_mandatory_address_hints_are_not_exposed() {
        for (priority, target, params) in
            [(0, vec![0], vec![]), (1, b"\x04evil\x07example\0".to_vec(), vec![]), (1, vec![0], vec![(0, vec![0, 4]), (4, vec![203, 0, 113, 1])])]
        {
            let refs = params.iter().map(|(k, v)| (*k, v.as_slice())).collect::<Vec<_>>();
            let (query, wire) = fixture(priority, &target, &refs);
            assert!(records(&wire, &query, &parse_question(&query).unwrap()).unwrap().is_empty());
        }
    }
    #[test]
    fn malformed_records_and_compression_do_not_panic_or_escape() {
        let (query, wire) = fixture(1, &[0], &[(5, b"ECH")]);
        let q = parse_question(&query).unwrap();
        for end in 0..wire.len() {
            assert!(records(&wire[..end], &query, &q).is_err());
        }
        let (query, wire) = fixture(1, &[0xc0, 12], &[(5, b"ECH")]);
        assert!(records(&wire, &query, &parse_question(&query).unwrap()).is_err());
        assert!(name(&[0xc0, 0], 0).is_err());
        let (query, wire) = fixture(1, &[0], &[(5, b"a"), (5, b"b")]);
        assert!(records(&wire, &query, &parse_question(&query).unwrap()).is_err());
    }
    #[test]
    fn invalid_and_mandatory_unknown_service_parameters_fail_closed() {
        for params in [
            vec![(1, b"\x00".as_slice())],
            vec![(1, b"\x08h2".as_slice())],
            vec![(2, b"x".as_slice())],
            vec![(2, b"".as_slice())],
            vec![(3, b"\x00\x00".as_slice())],
            vec![(4, b"bad".as_slice())],
            vec![(6, b"bad".as_slice())],
        ] {
            let (query, wire) = fixture(1, &[0], &params);
            assert!(records(&wire, &query, &parse_question(&query).unwrap()).is_err());
        }
        let (query, wire) = fixture(1, &[0], &[(0, &[0, 99]), (99, b"unknown alternate endpoint")]);
        assert!(records(&wire, &query, &parse_question(&query).unwrap()).unwrap().is_empty());
        let (query, wire) = fixture(1, &[0], &[(1, b"\x02h2"), (99, b"unknown alternate endpoint")]);
        let answer = records(&wire, &query, &parse_question(&query).unwrap()).unwrap();
        assert!(!answer[0].params.windows(8).any(|v| v == b"unknown "));
        let mut altered = wire.clone();
        altered[0] ^= 1;
        assert!(records(&altered, &query, &parse_question(&query).unwrap()).is_err());
        altered = wire;
        altered[2] |= 2;
        assert!(records(&altered, &query, &parse_question(&query).unwrap()).is_err());
    }

    fn routed(ech: bool, route: &str, calls: Arc<std::sync::atomic::AtomicUsize>) -> crate::router::Router {
        let text = format!(
            "[Proxy]\nP=http,127.0.0.1,1\n[Egress Guard]\nech={ech}\nprivate=domains=private.example,policy=P,expect-ip=198.51.100.9\n[Rule]\nFINAL,{route}\n"
        );
        let mut router = crate::router::Router::new(&crate::config::Config::parse(&text).unwrap()).unwrap();
        router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.5" } else { "198.51.100.9" }.parse().unwrap()) })));
        router.set_guard_https_probe(Arc::new(move |node, query| {
            assert_eq!(node, "P");
            assert_eq!(parse_question(query).unwrap().name, "private.example");
            calls.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
            let (_, mut wire) = fixture(1, &[0], &[(1, b"\x02h2"), (4, &[203, 0, 113, 9]), (5, b"ECH")]);
            wire[..2].copy_from_slice(&query[..2]);
            Ok(wire)
        }));
        router
    }

    #[tokio::test]
    async fn routed_ech_is_opt_in_uses_the_original_guard_and_keeps_fake_identity() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let calls = Arc::new(AtomicUsize::new(0));
        let old_router = routed(false, "P", calls.clone());
        let dns = FakeDns::new("198.18.0.0".parse().unwrap(), 15, vec![]);
        let (_, query) = build_query("private.example", 65).unwrap();
        let old = dns.handle_routed(&query, Some(&old_router)).await.unwrap();
        assert_eq!(be16(&old, 6), Some(0));
        assert_eq!(calls.load(Ordering::SeqCst), 0);
        let router = routed(true, "P", calls.clone());
        for _ in 0..2 {
            let (_, query) = build_query("private.example", 65).unwrap();
            let answer = dns.handle_routed(&query, Some(&router)).await.unwrap();
            assert_eq!(&answer[..2], &query[..2]);
            assert_eq!(be16(&answer, 6), Some(1));
            assert!(answer.windows(3).any(|v| v == b"ECH"));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 1, "one router-scoped lookup within TTL");
        let (_, a) = build_query("private.example", 1).unwrap();
        let answer = dns.handle_routed(&a, Some(&router)).await.unwrap();
        let IpAddr::V4(ip) = parse_a_records(&answer, be16(&a, 0).unwrap()).unwrap()[0] else { panic!("fake IPv4 address required") };
        assert_eq!(dns.lookup(ip).as_deref(), Some("private.example"));
        let _pool = crate::fakeip::install(dns.pool().clone());
        let mut ctx = crate::rule::ConnInfo::default();
        ctx.sniffed_domain = Some("public.ech.example".into());
        let decision = router.decide_with(&Target::new(&ip.to_string(), 443), &ctx).await.unwrap();
        assert_eq!(decision.guard, Some(0));
        assert_eq!(decision.outbound, "P");
        router.guard().invalidate_all();
        dns.handle_routed(&query, Some(&router)).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 2, "network invalidation discards HTTPS cache");
        let other = routed(true, "P", calls.clone());
        dns.handle_routed(&query, Some(&other)).await.unwrap();
        assert_eq!(calls.load(Ordering::SeqCst), 3, "identical node names in another router do not share answers");
    }

    #[tokio::test]
    async fn https_does_not_cache_zero_ttl_or_accept_an_old_network_result() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let calls = Arc::new(AtomicUsize::new(0));
        let mut router = routed(true, "P", calls.clone());
        router.set_guard_https_probe(Arc::new({
            let calls = calls.clone();
            move |_, query| {
                calls.fetch_add(1, Ordering::SeqCst);
                let (_, mut wire) = fixture(1, &[0], &[(5, b"ECH")]);
                wire[..2].copy_from_slice(&query[..2]);
                let owner_end = question_end(&wire).unwrap() + 2;
                wire[owner_end + 4..owner_end + 8].copy_from_slice(&0u32.to_be_bytes());
                Ok(wire)
            }
        }));
        let dns = FakeDns::new("198.18.0.0".parse().unwrap(), 15, vec![]);
        let (_, query) = build_query("private.example", 65).unwrap();
        for _ in 0..2 {
            assert_eq!(be16(&dns.handle_routed(&query, Some(&router)).await.unwrap(), 6), Some(1));
        }
        assert_eq!(calls.load(Ordering::SeqCst), 2);
        let weak = Arc::new(Mutex::new(std::sync::Weak::<crate::router::Router>::new()));
        router.set_guard_https_probe(Arc::new({
            let weak = weak.clone();
            move |_, query| {
                weak.lock().upgrade().unwrap().guard().invalidate_all();
                let (_, mut wire) = fixture(1, &[0], &[(5, b"ECH")]);
                wire[..2].copy_from_slice(&query[..2]);
                Ok(wire)
            }
        }));
        let router = Arc::new(router);
        *weak.lock() = Arc::downgrade(&router);
        assert_eq!(be16(&dns.handle_routed(&query, Some(&router)).await.unwrap(), 6), Some(0));
        assert!(router.guard().https_cache.0.lock().is_empty());
    }

    #[tokio::test]
    async fn denied_or_failed_ech_queries_never_fall_back_to_physical_dns() {
        use std::sync::atomic::{AtomicUsize, Ordering};
        let calls = Arc::new(AtomicUsize::new(0));
        let dns = FakeDns::new("198.18.0.0".parse().unwrap(), 15, vec!["127.0.0.1:1".parse().unwrap()]);
        let (_, query) = build_query("private.example", 65).unwrap();
        let direct = routed(true, "DIRECT", calls.clone());
        assert_eq!(be16(&dns.handle_routed(&query, Some(&direct)).await.unwrap(), 6), Some(0));
        assert_eq!(calls.load(Ordering::SeqCst), 0, "DIRECT is refused before DoH");
        let mut failed = routed(true, "P", calls);
        failed.set_guard_https_probe(Arc::new(|node, _| {
            assert_eq!(node, "P");
            bail!("fixture failure")
        }));
        assert_eq!(be16(&dns.handle_routed(&query, Some(&failed)).await.unwrap(), 6), Some(0));
    }
}
