//! DIRECT policies with options: `Corp = direct, interface=utun4, dns-follow-interface=true`.
//!
//! Sluice's own connections normally leave by the physical interface, bypassing other VPNs.
//! A policy with `interface=` pins its connections to that interface instead (a corporate
//! VPN's `utun`, a second NIC), so rules can send intranet traffic through it. With
//! `dns-follow-interface`, names are resolved by that interface's own DNS servers over the
//! interface. `allow-other-interface` falls back to the physical egress when the interface
//! is missing; otherwise connections fail.

use parking_lot::Mutex;
use std::collections::HashMap;
use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{Duration, Instant};

use anyhow::{bail, Result};

use crate::util::{connect_tcp, with_binding, Binding, Target};

#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct Config {
    /// Empty: a plain alias of DIRECT.
    pub interface: String,
    pub allow_other_interface: bool,
    pub dns_follow_interface: bool,
}

fn truthy(v: Option<String>) -> bool {
    matches!(v.as_deref().map(str::to_ascii_lowercase).as_deref(), Some("true" | "1" | "yes"))
}

impl Config {
    pub fn parse(params: &mut HashMap<String, String>) -> Result<Self> {
        let interface = params.remove("interface").unwrap_or_default().trim().to_string();
        let allow_other_interface = truthy(params.remove("allow-other-interface"));
        let dns_follow_interface = truthy(params.remove("dns-follow-interface"));
        if interface.is_empty() && (allow_other_interface || dns_follow_interface) {
            bail!("allow-other-interface and dns-follow-interface need interface=");
        }
        if interface.contains(|c: char| c.is_whitespace() || c == '/') {
            bail!("bad interface name {interface:?}");
        }
        Ok(Config { interface, allow_other_interface, dns_follow_interface })
    }

    pub fn to_line(&self, parts: &mut Vec<String>) {
        parts.push("direct".into());
        if !self.interface.is_empty() {
            parts.push(format!("interface={}", self.interface));
            if self.allow_other_interface {
                parts.push("allow-other-interface=true".into());
            }
            if self.dns_follow_interface {
                parts.push("dns-follow-interface=true".into());
            }
        }
    }
}

/// How long an interface lookup (index, DNS servers) is reused.
const REFRESH: Duration = Duration::from_secs(5);

pub struct BoundDirect {
    config: Arc<Config>,
    cache: Mutex<Option<(Instant, Option<Binding>)>>,
}

impl BoundDirect {
    pub fn new(config: Config) -> Self {
        BoundDirect { config: Arc::new(config), cache: Mutex::new(None) }
    }

    /// The binding for new connections; `None` falls back to the normal egress.
    pub(crate) async fn binding(&self) -> Result<Option<Binding>> {
        if let Some((at, b)) = self.cache.lock().as_ref() {
            if at.elapsed() < REFRESH {
                return Ok(b.clone());
            }
        }
        let config = self.config.clone();
        let binding = tokio::task::spawn_blocking(move || lookup(&config)).await??;
        *self.cache.lock() = Some((Instant::now(), binding.clone()));
        Ok(binding)
    }

    pub async fn connect(&self, target: &Target) -> Result<tokio::net::TcpStream> {
        let binding = self.binding().await?;
        with_binding(binding, connect_tcp(&target.host_str(), target.port)).await
    }

    pub async fn open_udp(&self) -> Result<crate::udp::UdpPipe> {
        Ok(crate::udp::direct_bound(self.binding().await?))
    }
}

fn lookup(config: &Config) -> Result<Option<Binding>> {
    let iface = &config.interface;
    let Some(if_index) = crate::sysnet::if_index(iface) else {
        if config.allow_other_interface {
            return Ok(None);
        }
        bail!("interface {iface} is not available (allow-other-interface=true falls back to the normal egress)");
    };
    // In enhanced mode our own /1 routes would capture sockets bound to another interface.
    if crate::util::egress_index().is_some_and(|egress| egress != if_index) {
        crate::sysnet::ensure_bound_scoped_default(iface)?;
    }
    let dns = config
        .dns_follow_interface
        .then(|| crate::policy::interface_dns(iface).into_iter().map(|ip| SocketAddr::new(ip, 53)).collect::<Vec<_>>())
        .filter(|servers| !servers.is_empty());
    if config.dns_follow_interface && dns.is_none() {
        log::debug!("DIRECT via {iface}: the interface has no DNS servers; using the normal resolver");
    }
    Ok(Some(Binding { if_index, dns }))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::{parse_proxy, ProxyDef};

    #[test]
    fn lines() {
        let (name, def) = parse_proxy("Corp = direct, interface=utun4, allow-other-interface=true, dns-follow-interface=true").unwrap();
        let ProxyDef::Direct(c) = &def else { panic!("{def:?}") };
        assert_eq!(c, &Config { interface: "utun4".into(), allow_other_interface: true, dns_follow_interface: true });
        let (_, again) = parse_proxy(&def.to_line(&name)).unwrap();
        assert!(matches!(again, ProxyDef::Direct(ref c2) if c2 == c));
        assert!(matches!(parse_proxy("Plain = direct").unwrap().1, ProxyDef::Direct(ref c) if c.interface.is_empty()));
        assert!(parse_proxy("Bad = direct, dns-follow-interface=true").is_err());
        assert!(parse_proxy("Bad = direct, interface=utun4, mystery=1").is_err());
    }

    #[tokio::test]
    async fn missing_interface_fails_unless_fallback_is_allowed() {
        let strict = BoundDirect::new(Config { interface: "nonexistent9".into(), ..Default::default() });
        let err = format!("{:#}", strict.connect(&Target::new("127.0.0.1", 9)).await.unwrap_err());
        assert!(err.contains("interface nonexistent9 is not available"), "{err}");
        let lenient = BoundDirect::new(Config { interface: "nonexistent9".into(), allow_other_interface: true, ..Default::default() });
        assert!(lenient.binding().await.unwrap().is_none());
    }

    /// A real loopback connection through a policy bound to lo0, with the binding visible
    /// to the socket code in the spawned connect attempts.
    #[tokio::test]
    async fn bound_connections_use_the_interface() {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move {
            let _ = listener.accept().await;
        });
        let loopback = if cfg!(target_os = "linux") { "lo" } else { "lo0" };
        let bound = BoundDirect::new(Config { interface: loopback.into(), ..Default::default() });
        let b = bound.binding().await.unwrap().unwrap();
        assert_eq!(Some(b.if_index), crate::sysnet::if_index(loopback));
        assert!(bound.connect(&Target::new("127.0.0.1", port)).await.is_ok());
        let seen = with_binding(Some(b.clone()), async { crate::util::binding().map(|x| x.if_index) }).await;
        assert_eq!(seen, Some(b.if_index));
        assert!(crate::util::binding().is_none());
    }
}
