//! Stamps the release version into the binary as the `SLUICE_VERSION` compile-time env var.
//!
//! `scripts/build-app.sh` exports `SLUICE_VERSION` (the tag / `VERSION` it packages with) so
//! the core's crash reports, `Sluice/<version>` headers and the app all report the same
//! version. A plain `cargo build` without that override falls back to Cargo.toml's version.

fn main() {
    println!("cargo:rerun-if-env-changed=SLUICE_VERSION");
    let version = std::env::var("SLUICE_VERSION")
        .unwrap_or_else(|_| env!("CARGO_PKG_VERSION").to_string());
    println!("cargo:rustc-env=SLUICE_VERSION={version}");
}