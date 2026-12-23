use anyhow::{ensure, Result};
use parking_lot::Mutex;
use std::{
    collections::BTreeMap,
    path::PathBuf,
    sync::{Arc, OnceLock, Weak},
};
type Values = BTreeMap<String, BTreeMap<String, String>>;
#[derive(Default)]
pub struct Store {
    values: Mutex<Values>,
    path: Option<PathBuf>,
    uid: u32,
    dirty: std::sync::atomic::AtomicBool,
}
impl Store {
    pub fn open(path: Option<PathBuf>, uid: u32) -> Arc<Self> {
        static STORES: OnceLock<Mutex<BTreeMap<PathBuf, Weak<Store>>>> = OnceLock::new();
        let mut stores = STORES.get_or_init(Default::default).lock();
        if let Some(store) = path.as_ref().and_then(|p| stores.get(p)).and_then(Weak::upgrade) {
            return store;
        }
        // A store that exists but cannot be read is kept as it is: this run works in memory
        // and never writes over it. Only a missing file is an empty store.
        let (values, persist) = match path.as_ref().map(|p| crate::resource_cache::read(p)) {
            None => (Values::default(), true),
            Some(Err(e)) if e.kind() == std::io::ErrorKind::NotFound => (Values::default(), true),
            Some(read) => match read.ok().and_then(|v| serde_json::from_slice::<Values>(&v).ok()) {
                Some(values) => (values, true),
                None => {
                    log::warn!("script store {}: unreadable; kept as is, changes this run are not saved", path.as_ref().unwrap().display());
                    (Values::default(), false)
                }
            },
        };
        let store = Arc::new(Self { path: path.clone().filter(|_| persist), uid, values: Mutex::new(values), dirty: false.into() });
        if let Some(path) = path {
            stores.insert(path, Arc::downgrade(&store));
        }
        store
    }
    pub fn read(&self, scope: &str, key: &str) -> Option<String> {
        self.values.lock().get(scope)?.get(key).cloned()
    }
    /// The limits of one entry.
    pub fn accepts(key: &str, value: Option<&str>) -> Result<()> {
        ensure!(key.len() <= 1024, "store key too long");
        ensure!(value.is_none_or(|v| v.len() <= 1024 * 1024), "store value exceeds 1 MB");
        Ok(())
    }
    pub fn write(&self, scope: &str, key: &str, value: Option<String>) -> Result<()> {
        Self::accepts(key, value.as_deref())?;
        let mut values = self.values.lock();
        let Some(value) = value else {
            if let Some(entries) = values.get_mut(scope) {
                if entries.remove(key).is_some() {
                    self.dirty.store(true, std::sync::atomic::Ordering::Release);
                }
                if entries.is_empty() {
                    values.remove(scope);
                }
            }
            return Ok(());
        };
        // Sizes as saved: JSON escaping can make a value six times longer (`\u0000`), and the
        // saved file must stay within what the cache reader accepts (32 MiB).
        let total: usize = values.iter().map(|(s, kv)| encoded(s) + kv.iter().map(|(k, v)| encoded(k) + encoded(v)).sum::<usize>()).sum();
        let old = values.get(scope).and_then(|v| v.get(key)).map_or(0, |v| encoded(key) + encoded(v));
        let scope_size = if values.contains_key(scope) { 0 } else { encoded(scope) };
        ensure!(total.saturating_sub(old) + encoded(&value) + encoded(key) + scope_size <= 16 * 1024 * 1024, "store exceeds 16 MB");
        let entries = values.entry(scope.into()).or_default();
        entries.insert(key.into(), value);
        self.dirty.store(true, std::sync::atomic::Ordering::Release);
        Ok(())
    }
    pub fn flush(&self) -> Result<()> {
        let values = self.values.lock();
        if self.dirty.load(std::sync::atomic::Ordering::Acquire) {
            if let Some(path) = &self.path {
                crate::resource_cache::atomic_write(path, &serde_json::to_vec(&*values)?, self.uid, None)?;
            }
            self.dirty.store(false, std::sync::atomic::Ordering::Release);
        }
        Ok(())
    }
}

/// Bytes `text` takes inside a JSON string, as `serde_json` writes it.
fn encoded(text: &str) -> usize {
    text.bytes()
        .map(|b| match b {
            b'"' | b'\\' | b'\n' | b'\r' | b'\t' | 0x08 | 0x0c => 2,
            0..=0x1f => 6,
            _ => 1,
        })
        .sum()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escaped_values_count_at_their_saved_size() {
        assert_eq!(encoded("a\u{0}\"\n"), 1 + 6 + 2 + 2);
        let store = Store::open(None, 0);
        // 1 MiB of NUL is 6 MiB once saved: the third such value no longer fits in 16 MB.
        for key in ["a", "b"] {
            store.write("s", key, Some("\u{0}".repeat(1024 * 1024))).unwrap();
        }
        assert!(store.write("s", "c", Some("\u{0}".repeat(1024 * 1024))).is_err());
        assert!(serde_json::to_vec(&*store.values.lock()).unwrap().len() <= 32 << 20);
    }

    #[test]
    fn a_full_store_allows_replacement_and_deletion_and_keeps_no_empty_scopes() {
        let store = Store::open(None, 0);
        for index in 0..15 {
            store.write("s", &format!("{index:02}"), Some("x".repeat(1024 * 1024))).unwrap();
        }
        let remaining = 16 * 1024 * 1024 - (1 + 15 * (2 + 1024 * 1024)) - 2;
        store.write("s", "15", Some("x".repeat(remaining))).unwrap();
        assert!(store.write("s", "16", Some("x".into())).is_err());
        store.write("s", "15", Some("y".repeat(remaining))).unwrap();
        store.write("s", "00", None).unwrap();
        assert!(store.read("s", "00").is_none());
        store.write("other", "key", None).unwrap();
        assert!(!store.values.lock().contains_key("other"));
        store.write("other", "key", Some("value".into())).unwrap();
        store.write("other", "key", None).unwrap();
        assert!(!store.values.lock().contains_key("other"));
    }
}
