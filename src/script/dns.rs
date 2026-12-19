use anyhow::{ensure, Result};
use serde_json::Value;
use std::net::IpAddr;
#[derive(Debug)]
pub enum Answer {
    Addresses(Vec<IpAddr>, Option<u32>),
    Servers(Vec<crate::dns::Server>),
    Fallback,
}
pub fn answer(value: &Value) -> Result<Answer> {
    let keys: Vec<_> = ["address", "addresses", "server", "servers"].into_iter().filter(|k| value.get(k).is_some()).collect();
    if keys.is_empty() {
        return Ok(Answer::Fallback);
    }
    ensure!(keys.len() == 1, "DNS script must return exactly one of address, addresses, server, servers");
    let key = keys[0];
    let v = &value[key];
    let values: Vec<&str> = if matches!(key, "addresses" | "servers") {
        v.as_array()
            .ok_or_else(|| anyhow::anyhow!("DNS script expected array"))?
            .iter()
            .map(|v| v.as_str().ok_or_else(|| anyhow::anyhow!("DNS script expected text")))
            .collect::<Result<_>>()?
    } else {
        vec![v.as_str().ok_or_else(|| anyhow::anyhow!("DNS script expected text"))?]
    };
    ensure!(!values.is_empty() && values.len() <= 64, "DNS script expected 1..64 values");
    if key.starts_with("address") {
        let ttl = value.get("ttl").map(|v| v.as_u64().and_then(|n| u32::try_from(n).ok()).ok_or_else(|| anyhow::anyhow!("invalid DNS ttl"))).transpose()?;
        Ok(Answer::Addresses(values.into_iter().map(str::parse).collect::<Result<_, _>>()?, ttl))
    } else {
        Ok(Answer::Servers(values.into_iter().map(crate::dns::Server::parse).collect::<Result<_>>()?))
    }
}
