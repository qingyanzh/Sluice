//! A Clash/mihomo YAML file's nodes.
#![no_main]
libfuzzer_sys::fuzz_target!(|text: &str| {
    let _ = sluice::yaml_nodes::parse_with_metadata(text, false);
});
