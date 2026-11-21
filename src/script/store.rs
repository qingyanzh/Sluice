use std::{collections::BTreeMap, path::PathBuf, sync::{Arc, Mutex, OnceLock, Weak}};
use anyhow::{ensure, Result};
type Values = BTreeMap<String, BTreeMap<String, String>>;
#[derive(Default)]
pub struct Store { values: Mutex<Values>, path: Option<PathBuf>, uid: u32, dirty: std::sync::atomic::AtomicBool }
impl Store {
    pub fn open(path: Option<PathBuf>, uid: u32) -> Arc<Self> {
        static STORES: OnceLock<Mutex<BTreeMap<PathBuf, Weak<Store>>>> = OnceLock::new();
        let mut stores = STORES.get_or_init(Default::default).lock().unwrap();
        if let Some(store) = path.as_ref().and_then(|p| stores.get(p)).and_then(Weak::upgrade) { return store; }
        let values = path.as_ref().and_then(|p| crate::resource_cache::read(p).ok()).and_then(|v| serde_json::from_slice(&v).ok()).unwrap_or_default();
        let store = Arc::new(Self { path: path.clone(), uid, values: Mutex::new(values), dirty: false.into() });
        if let Some(path) = path { stores.insert(path, Arc::downgrade(&store)); }
        store
    }
    pub fn read(&self, scope: &str, key: &str) -> Option<String> { self.values.lock().unwrap().get(scope)?.get(key).cloned() }
    pub fn write(&self, scope: &str, key: &str, value: Option<String>) -> Result<()> {
        ensure!(key.len() <= 1024, "store key too long");
        ensure!(value.as_ref().is_none_or(|v| v.len() <= 1024*1024), "store value exceeds 1 MB");
        let mut values = self.values.lock().unwrap();
        let Some(value) = value else {
            if let Some(entries) = values.get_mut(scope) {
                if entries.remove(key).is_some() { self.dirty.store(true, std::sync::atomic::Ordering::Release); }
                if entries.is_empty() { values.remove(scope); }
            }
            return Ok(());
        };
        let total: usize = values.iter().map(|(s, kv)| s.len() + kv.iter().map(|(k,v)| k.len()+v.len()).sum::<usize>()).sum();
        let old = values.get(scope).and_then(|v| v.get(key)).map_or(0, |v| key.len() + v.len());
        let scope_size = if values.contains_key(scope) { 0 } else { scope.len() };
        ensure!(total.saturating_sub(old) + value.len() + key.len() + scope_size <= 16*1024*1024, "store exceeds 16 MB");
        let entries = values.entry(scope.into()).or_default();
        entries.insert(key.into(), value);
        self.dirty.store(true, std::sync::atomic::Ordering::Release);
        Ok(())
    }
    pub fn flush(&self) -> Result<()> {
        let values = self.values.lock().unwrap();
        if self.dirty.load(std::sync::atomic::Ordering::Acquire) {
            if let Some(path) = &self.path { crate::resource_cache::atomic_write(path, &serde_json::to_vec(&*values)?, self.uid, None)?; }
            self.dirty.store(false, std::sync::atomic::Ordering::Release);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_full_store_allows_replacement_and_deletion_and_keeps_no_empty_scopes() {
        let store = Store::open(None, 0);
        for index in 0..15 { store.write("s", &format!("{index:02}"), Some("x".repeat(1024*1024))).unwrap(); }
        let remaining = 16*1024*1024 - (1 + 15*(2 + 1024*1024)) - 2;
        store.write("s", "15", Some("x".repeat(remaining))).unwrap();
        assert!(store.write("s", "16", Some("x".into())).is_err());
        store.write("s", "15", Some("y".repeat(remaining))).unwrap();
        store.write("s", "00", None).unwrap();
        assert!(store.read("s", "00").is_none());
        store.write("other", "key", None).unwrap();
        assert!(!store.values.lock().unwrap().contains_key("other"));
        store.write("other", "key", Some("value".into())).unwrap();
        store.write("other", "key", None).unwrap();
        assert!(!store.values.lock().unwrap().contains_key("other"));
    }
}
