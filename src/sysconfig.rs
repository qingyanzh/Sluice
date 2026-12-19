//! Reads macOS's SystemConfiguration dynamic store (what `scutil` shows) in process.
//!
//! The outgoing network used to be read by starting `scutil`, `networksetup` and `ifconfig`
//! and killing each after 500 ms. Under load (builds, many processes starting) a command
//! could miss that deadline and its empty output was taken for "no network": a phantom
//! network change that made the egress guard close every guarded connection. Reading the
//! store directly takes microseconds, and when it cannot be read at all the caller is told
//! so (`Store::open` is None) instead of being handed an empty answer.

use std::collections::HashMap;

/// A value in the store, as far as Sluice reads it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Value {
    Text(String),
    /// An array; items that are not text are left out.
    List(Vec<String>),
    Data(Vec<u8>),
    /// Numbers, booleans, dictionaries: present, not read.
    Other,
}

/// One key's dictionary: field name → value.
pub type Dict = HashMap<String, Value>;

impl Value {
    pub fn text(&self) -> Option<&str> {
        match self {
            Value::Text(t) if !t.is_empty() => Some(t),
            _ => None,
        }
    }
    pub fn list(&self) -> &[String] {
        match self {
            Value::List(items) => items,
            _ => &[],
        }
    }
}

/// Text of `field` in `dict`, when present and not empty.
pub fn text(dict: Option<&Dict>, field: &str) -> Option<String> {
    dict?.get(field)?.text().map(str::to_string)
}

/// The text items of the array `field`.
pub fn list(dict: Option<&Dict>, field: &str) -> Vec<String> {
    dict.and_then(|d| d.get(field)).map(|v| v.list().to_vec()).unwrap_or_default()
}

/// Where keys are read from: the live store, or a fixed table in tests.
pub trait Source {
    /// The dictionary at `key`; None when the key does not exist.
    fn get(&self, key: &str) -> Option<Dict>;
    /// The keys matching the regular expression `pattern`.
    fn keys(&self, pattern: &str) -> Vec<String>;
}

impl Source for HashMap<String, Dict> {
    fn get(&self, key: &str) -> Option<Dict> {
        HashMap::get(self, key).cloned()
    }
    fn keys(&self, pattern: &str) -> Vec<String> {
        let Ok(re) = regex::Regex::new(&format!("^(?:{pattern})$")) else { return Vec::new() };
        let mut keys: Vec<String> = HashMap::keys(self).filter(|k| re.is_match(k)).cloned().collect();
        keys.sort();
        keys
    }
}

#[cfg(target_os = "macos")]
pub use imp::{Publisher, Store};

/// A dictionary to publish: field name → text or list of texts.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Field {
    Text(String),
    List(Vec<String>),
}

#[cfg(target_os = "macos")]
mod imp {
    use super::{Dict, Source, Value};
    use std::ffi::c_void;
    use std::os::raw::c_char;

    type CFRef = *const c_void;
    const UTF8: u32 = 0x0800_0100;

    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        fn CFRelease(cf: CFRef);
        fn CFGetTypeID(cf: CFRef) -> usize;
        fn CFStringGetTypeID() -> usize;
        fn CFArrayGetTypeID() -> usize;
        fn CFDataGetTypeID() -> usize;
        fn CFDictionaryGetTypeID() -> usize;
        fn CFStringCreateWithBytes(alloc: CFRef, bytes: *const u8, length: isize, encoding: u32, external: u8) -> CFRef;
        fn CFStringGetLength(string: CFRef) -> isize;
        fn CFStringGetMaximumSizeForEncoding(length: isize, encoding: u32) -> isize;
        fn CFStringGetCString(string: CFRef, buffer: *mut c_char, size: isize, encoding: u32) -> u8;
        fn CFArrayGetCount(array: CFRef) -> isize;
        fn CFArrayGetValueAtIndex(array: CFRef, index: isize) -> CFRef;
        fn CFDataGetLength(data: CFRef) -> isize;
        fn CFDataGetBytePtr(data: CFRef) -> *const u8;
        fn CFDictionaryGetCount(dict: CFRef) -> isize;
        fn CFDictionaryGetKeysAndValues(dict: CFRef, keys: *mut CFRef, values: *mut CFRef);
    }
    #[link(name = "SystemConfiguration", kind = "framework")]
    extern "C" {
        fn SCDynamicStoreCreate(alloc: CFRef, name: CFRef, callout: *const c_void, context: *mut c_void) -> CFRef;
        fn SCDynamicStoreCopyValue(store: CFRef, key: CFRef) -> CFRef;
        fn SCDynamicStoreCopyKeyList(store: CFRef, pattern: CFRef) -> CFRef;
        fn SCDynamicStoreAddTemporaryValue(store: CFRef, key: CFRef, value: CFRef) -> u8;
        fn SCDynamicStoreRemoveValue(store: CFRef, key: CFRef) -> u8;
    }
    #[link(name = "CoreFoundation", kind = "framework")]
    extern "C" {
        static kCFTypeArrayCallBacks: c_void;
        static kCFTypeDictionaryKeyCallBacks: c_void;
        static kCFTypeDictionaryValueCallBacks: c_void;
        fn CFArrayCreate(alloc: CFRef, values: *const CFRef, count: isize, callbacks: *const c_void) -> CFRef;
        fn CFDictionaryCreate(
            alloc: CFRef,
            keys: *const CFRef,
            values: *const CFRef,
            count: isize,
            key_callbacks: *const c_void,
            value_callbacks: *const c_void,
        ) -> CFRef;
    }

    /// A session that publishes temporary keys: configd removes them when the session ends,
    /// so they never outlive the process that wrote them (a crash included). Writing needs root.
    pub struct Publisher(CFRef);

    // SAFETY: an SCDynamicStore session may be used from any thread; callers serialize use.
    unsafe impl Send for Publisher {}

    impl Publisher {
        pub fn open() -> Option<Self> {
            Store::open().map(|store| {
                let session = Publisher(store.0);
                std::mem::forget(store);
                session
            })
        }

        /// Replaces `key` with `fields` as a temporary value of this session.
        pub fn publish(&self, key: &str, fields: &[(&str, super::Field)]) -> bool {
            let Some(cf_key) = cf_string(key) else { return false };
            let mut owned: Vec<CFRef> = Vec::new();
            let mut keys: Vec<CFRef> = Vec::new();
            let mut values: Vec<CFRef> = Vec::new();
            // SAFETY: every CF object created here is pushed to `owned` and released once at
            // the end; arrays and dictionaries retain what they hold.
            unsafe {
                for (name, field) in fields {
                    let Some(name) = cf_string(name) else { continue };
                    owned.push(name);
                    let value = match field {
                        super::Field::Text(text) => cf_string(text).unwrap_or(std::ptr::null()),
                        super::Field::List(items) => {
                            let strings: Vec<CFRef> = items.iter().filter_map(|i| cf_string(i)).collect();
                            let array = CFArrayCreate(std::ptr::null(), strings.as_ptr(), strings.len() as isize, &kCFTypeArrayCallBacks);
                            owned.extend(strings);
                            array
                        }
                    };
                    if value.is_null() {
                        continue;
                    }
                    owned.push(value);
                    keys.push(name);
                    values.push(value);
                }
                let dict = CFDictionaryCreate(
                    std::ptr::null(),
                    keys.as_ptr(),
                    values.as_ptr(),
                    keys.len() as isize,
                    &kCFTypeDictionaryKeyCallBacks,
                    &kCFTypeDictionaryValueCallBacks,
                );
                SCDynamicStoreRemoveValue(self.0, cf_key);
                let ok = !dict.is_null() && SCDynamicStoreAddTemporaryValue(self.0, cf_key, dict) != 0;
                if !dict.is_null() {
                    CFRelease(dict);
                }
                CFRelease(cf_key);
                for cf in owned {
                    CFRelease(cf);
                }
                ok
            }
        }

        /// Removes `key`; true when it is gone (also when it was not there).
        pub fn remove(&self, key: &str) -> bool {
            let Some(cf_key) = cf_string(key) else { return false };
            // SAFETY: the key is owned here and released once.
            unsafe {
                SCDynamicStoreRemoveValue(self.0, cf_key);
                CFRelease(cf_key);
            }
            Store::open().is_some_and(|store| store.get(key).is_none())
        }
    }

    impl Drop for Publisher {
        // SAFETY: the session was created by SCDynamicStoreCreate and is released once; its
        // temporary keys go with it.
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) }
        }
    }

    /// An open connection to the dynamic store (configd), for one reading.
    pub struct Store(CFRef);

    impl Store {
        /// None when configd cannot be reached (a sandbox without access, configd
        /// restarting): the network is then unknown, not absent.
        pub fn open() -> Option<Self> {
            let name = cf_string("Sluice")?;
            // SAFETY: `name` is a valid CFString released right after; no callout or
            // context, so the store holds no pointers into this function.
            let store = unsafe {
                let store = SCDynamicStoreCreate(std::ptr::null(), name, std::ptr::null(), std::ptr::null_mut());
                CFRelease(name);
                store
            };
            (!store.is_null()).then_some(Store(store))
        }
    }

    impl Drop for Store {
        // SAFETY: the store was created by SCDynamicStoreCreate and is released once.
        fn drop(&mut self) {
            unsafe { CFRelease(self.0) }
        }
    }

    impl Source for Store {
        fn get(&self, key: &str) -> Option<Dict> {
            let key = cf_string(key)?;
            // SAFETY: `key` and the copied value are owned here and released once; the
            // dictionary's keys and values are borrowed from `value` and copied out while
            // it is alive.
            unsafe {
                let value = SCDynamicStoreCopyValue(self.0, key);
                CFRelease(key);
                if value.is_null() {
                    return None;
                }
                let dict = (CFGetTypeID(value) == CFDictionaryGetTypeID()).then(|| dictionary(value));
                CFRelease(value);
                dict
            }
        }

        fn keys(&self, pattern: &str) -> Vec<String> {
            let Some(pattern) = cf_string(pattern) else { return Vec::new() };
            // SAFETY: `pattern` and the copied array are owned here and released once; the
            // array's strings are copied out while it is alive.
            unsafe {
                let list = SCDynamicStoreCopyKeyList(self.0, pattern);
                CFRelease(pattern);
                if list.is_null() {
                    return Vec::new();
                }
                let keys = value(list).list().to_vec();
                CFRelease(list);
                keys
            }
        }
    }

    fn cf_string(text: &str) -> Option<CFRef> {
        // SAFETY: the bytes are valid for the call and copied by Core Foundation.
        let string = unsafe { CFStringCreateWithBytes(std::ptr::null(), text.as_ptr(), text.len() as isize, UTF8, 0) };
        (!string.is_null()).then_some(string)
    }

    /// # Safety
    /// `dict` must be a live CFDictionary.
    unsafe fn dictionary(dict: CFRef) -> Dict {
        let count = CFDictionaryGetCount(dict).max(0) as usize;
        let mut keys = vec![std::ptr::null(); count];
        let mut values = vec![std::ptr::null(); count];
        CFDictionaryGetKeysAndValues(dict, keys.as_mut_ptr(), values.as_mut_ptr());
        keys.into_iter().zip(values).filter_map(|(k, v)| Some((string(k)?, value(v)))).collect()
    }

    /// # Safety
    /// `cf` must be null or a live Core Foundation object.
    unsafe fn value(cf: CFRef) -> Value {
        if cf.is_null() {
            return Value::Other;
        }
        let kind = CFGetTypeID(cf);
        if kind == CFStringGetTypeID() {
            return string(cf).map_or(Value::Other, Value::Text);
        }
        if kind == CFDataGetTypeID() {
            let length = CFDataGetLength(cf).max(0) as usize;
            let bytes = CFDataGetBytePtr(cf);
            return Value::Data(if bytes.is_null() { Vec::new() } else { std::slice::from_raw_parts(bytes, length).to_vec() });
        }
        if kind == CFArrayGetTypeID() {
            let count = CFArrayGetCount(cf).max(0);
            return Value::List((0..count).filter_map(|i| string(CFArrayGetValueAtIndex(cf, i))).collect());
        }
        Value::Other
    }

    /// # Safety
    /// `cf` must be null or a live Core Foundation object.
    unsafe fn string(cf: CFRef) -> Option<String> {
        if cf.is_null() || CFGetTypeID(cf) != CFStringGetTypeID() {
            return None;
        }
        let size = CFStringGetMaximumSizeForEncoding(CFStringGetLength(cf), UTF8) + 1;
        let mut buffer = vec![0 as c_char; size.max(1) as usize];
        if CFStringGetCString(cf, buffer.as_mut_ptr(), buffer.len() as isize, UTF8) == 0 {
            return None;
        }
        Some(std::ffi::CStr::from_ptr(buffer.as_ptr()).to_string_lossy().into_owned())
    }

    #[cfg(test)]
    mod tests {
        use super::*;

        /// Writing needs root: a test (a user) is refused without side effects, and removing
        /// a key that is not there succeeds. Root's path is checked in the test VM.
        #[test]
        fn publishing_is_refused_to_a_user_and_removing_nothing_succeeds() {
            if unsafe { libc::geteuid() } == 0 {
                return;
            }
            let publisher = Publisher::open().expect("configd");
            let key = "State:/Network/Service/dev.sluice.Sluice.unit-test/DNS";
            assert!(!publisher.publish(key, &[("ServerAddresses", super::super::Field::List(vec!["192.0.2.1".into()]))]));
            assert!(Store::open().unwrap().get(key).is_none());
            assert!(publisher.remove(key));
        }

        /// The live store answers on any Mac with networking configured; a key that does
        /// not exist is None, not an error.
        #[test]
        fn the_live_store_reads_keys_and_reports_missing_ones() {
            let store = Store::open().expect("configd");
            assert!(store.get("State:/Network/Sluice/NoSuchKey").is_none());
            // Present on every Mac, with or without a network: the service order.
            let setup = store.get("Setup:/Network/Global/IPv4");
            assert!(setup.as_ref().is_none_or(|d| d.contains_key("ServiceOrder")), "{setup:?}");
        }
    }
}

/// The addresses each interface holds, from `getifaddrs` (no `ifconfig` process). None when
/// the list cannot be read.
pub fn interface_addresses(interface: &str) -> Option<Vec<std::net::IpAddr>> {
    let mut out = Vec::new();
    // SAFETY: the list from getifaddrs is walked while alive and freed once; names and
    // addresses are copied out before freeing.
    unsafe {
        let mut list: *mut libc::ifaddrs = std::ptr::null_mut();
        if libc::getifaddrs(&mut list) != 0 {
            return None;
        }
        let mut cursor = list;
        while !cursor.is_null() {
            let entry = &*cursor;
            cursor = entry.ifa_next;
            if entry.ifa_name.is_null() || std::ffi::CStr::from_ptr(entry.ifa_name).to_bytes() != interface.as_bytes() || entry.ifa_addr.is_null() {
                continue;
            }
            match i32::from((*entry.ifa_addr).sa_family) {
                libc::AF_INET => {
                    let sin = &*(entry.ifa_addr as *const libc::sockaddr_in);
                    out.push(std::net::IpAddr::from(u32::from_be(sin.sin_addr.s_addr).to_be_bytes()));
                }
                libc::AF_INET6 => {
                    let sin6 = &*(entry.ifa_addr as *const libc::sockaddr_in6);
                    out.push(std::net::IpAddr::from(sin6.sin6_addr.s6_addr));
                }
                _ => {}
            }
        }
        libc::freeifaddrs(list);
    }
    Some(out)
}
