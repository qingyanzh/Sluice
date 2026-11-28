//! Sluice accounts: the account service (email + key authentication, see
//! website/AUTH.md) and the edge gateway that serves the website and fronts the API.

pub mod account;
pub mod admin;
pub mod billing;
pub mod crypto;
mod entitlement;
pub mod gateway;
pub mod guard;
pub mod limit;
pub mod mail;
pub mod manage;
pub mod reports;
pub mod store;
pub mod visits;

use std::time::{SystemTime, UNIX_EPOCH};

/// Seconds since the Unix epoch.
pub fn now() -> i64 {
    SystemTime::now().duration_since(UNIX_EPOCH).map_or(0, |d| d.as_secs() as i64)
}

/// Reads an environment variable, or the default.
pub fn env(name: &str, default: &str) -> String {
    std::env::var(name).ok().filter(|v| !v.is_empty()).unwrap_or_else(|| default.to_string())
}
