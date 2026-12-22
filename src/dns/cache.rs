//! Answers kept for as long as their TTL allows.

use super::*;

pub(super) struct CacheEntry {
    pub(super) resp: Vec<u8>,
    pub(super) stored: Instant,
    pub(super) ttl: u32,
}

#[derive(Default)]
pub struct Cache {
    pub(super) map: HashMap<(String, u16), CacheEntry>,
    /// Advanced by every flush. A query records it before asking upstream and stores its
    /// answer only if it is unchanged, so a request made for the previous profile or network
    /// cannot put an old answer back after the flush.
    pub(super) generation: u64,
}

/// One cached answer, as listed by the API.
pub struct CachedAnswer {
    pub name: String,
    pub qtype: String,
    pub ttl_left: u32,
    pub ips: Vec<IpAddr>,
}

impl Cache {
    /// A copy of the cached response with `id` and aged TTLs, if it hasn't expired.
    pub(super) fn get(&mut self, name: &str, qtype: u16, id: u16, now: Instant) -> Option<Vec<u8>> {
        let key = (name.to_string(), qtype);
        let e = self.map.get(&key)?;
        let elapsed = now.saturating_duration_since(e.stored).as_secs() as u32;
        if elapsed >= e.ttl {
            self.map.remove(&key);
            return None;
        }
        let mut resp = e.resp.clone();
        resp[..2].copy_from_slice(&id.to_be_bytes());
        age_ttls(&mut resp, elapsed);
        Some(resp)
    }

    pub(super) fn put(&mut self, name: &str, qtype: u16, resp: &[u8], now: Instant) {
        let Some(ttl) = cache_ttl(resp) else { return };
        let key = (name.to_string(), qtype);
        if self.map.len() >= MAX_CACHE && !self.map.contains_key(&key) {
            self.map.retain(|_, e| now.saturating_duration_since(e.stored).as_secs() < e.ttl as u64);
            if self.map.len() >= MAX_CACHE {
                // Full of live answers: the oldest eighth goes, never the whole cache (it emptied
                // at once when full, and so did the panel's DNS list built from it).
                let mut by_age: Vec<_> = self.map.iter().map(|(k, e)| (e.stored, k.clone())).collect();
                by_age.sort_unstable_by_key(|entry| entry.0);
                for (_, old) in by_age.into_iter().take(MAX_CACHE / 8) {
                    self.map.remove(&old);
                }
            }
        }
        self.map.insert(key, CacheEntry { resp: resp.to_vec(), stored: now, ttl });
    }

    pub fn flush(&mut self) -> usize {
        let n = self.map.len();
        self.map.clear();
        self.generation = self.generation.wrapping_add(1);
        n
    }

    pub fn list(&self, now: Instant) -> Vec<CachedAnswer> {
        let mut out: Vec<CachedAnswer> = self
            .map
            .iter()
            .filter_map(|((name, qtype), e)| {
                let elapsed = now.saturating_duration_since(e.stored).as_secs() as u32;
                (elapsed < e.ttl).then(|| CachedAnswer { name: name.clone(), qtype: type_name(*qtype), ttl_left: e.ttl - elapsed, ips: answer_ips(&e.resp) })
            })
            .collect();
        out.sort_by(|a, b| (&a.name, &a.qtype).cmp(&(&b.name, &b.qtype)));
        out
    }
}

pub(super) static CACHE: Mutex<Option<Cache>> = Mutex::new(None);

pub(super) fn with_cache<T>(f: impl FnOnce(&mut Cache) -> T) -> T {
    f(CACHE.lock().get_or_insert_with(Cache::default))
}

pub fn flush_cache() -> usize {
    with_cache(Cache::flush)
}

pub fn cached_answers() -> Vec<CachedAnswer> {
    with_cache(|c| c.list(Instant::now()))
}

// ---------------------------------------------------------------- resolver
