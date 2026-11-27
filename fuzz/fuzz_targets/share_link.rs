//! One share link (`ss://`, `vmess://`, `vless://`, `trojan://`, `hysteria2://`...).
#![no_main]
libfuzzer_sys::fuzz_target!(|line: &str| {
    if let Ok((name, def)) = sluice::subscription::parse_link(line) {
        // What is accepted also prints as a profile line, which is read again.
        let printed = def.to_line(name.as_deref().unwrap_or("Imported"));
        let _ = sluice::config::parse_proxy(&printed);
    }
});
