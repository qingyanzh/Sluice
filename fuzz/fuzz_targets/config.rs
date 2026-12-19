//! A profile, and its first line read as one `[Proxy]` line.
#![no_main]
libfuzzer_sys::fuzz_target!(|text: &str| {
    let _ = sluice::config::Config::parse(text);
    if let Some(line) = text.lines().next() {
        let _ = sluice::config::parse_proxy(line);
    }
});
