//! A module (`.sgmodule`) read before it is added, and its argument line.
#![no_main]
libfuzzer_sys::fuzz_target!(|text: &str| {
    let _ = sluice::module::preview(text);
    let _ = sluice::module::parse_arguments(text);
});
