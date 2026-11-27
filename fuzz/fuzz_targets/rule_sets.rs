//! Binary rule sets: mihomo `.mrs` and sing-box `.srs`.
#![no_main]
libfuzzer_sys::fuzz_target!(|bytes: &[u8]| {
    sluice::fuzzing::rule_sets(bytes);
});
