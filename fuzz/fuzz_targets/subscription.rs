//! A downloaded subscription body (share links, base64, Clash/mihomo YAML, sing-box JSON)
//! and text pasted into the node library: whatever arrives, no panic.
#![no_main]
libfuzzer_sys::fuzz_target!(|text: &str| {
    let _ = sluice::subscription::parse(text);
    let _ = sluice::subscription::manual_nodes(text);
});
