//! IP forwarding for gateway mode, restored to what it was.

use super::*;

/// Gateway mode: IP forwarding on (IPv4 and IPv6) while enhanced mode runs, so devices
/// that use this Mac as their router reach the tunnel. Dropping it puts back what was there.
pub struct ForwardingGuard {
    pub(super) previous: Vec<(&'static str, String)>,
}

impl ForwardingGuard {
    pub fn enable() -> Result<Self> {
        let previous = enable_forwarding(|key| Ok(sh("/usr/sbin/sysctl", &["-n", key])?.trim().to_string()), &set_forwarding)?;
        log::info!("gateway mode: IP forwarding on");
        crate::capability::set("gateway", "forwarding", "IP forwarding on");
        *FORWARDING_AUDIT.lock() = true;
        Ok(ForwardingGuard { previous })
    }
}

impl Drop for ForwardingGuard {
    fn drop(&mut self) {
        let mut active = FORWARDING_AUDIT.lock();
        *active = false;
        restore_forwarding(&self.previous, &set_forwarding);
        crate::capability::record_check("gateway-forwarding", 0, 0, 0, 0);
        crate::capability::set("gateway", "off", "");
    }
}

pub(super) fn set_forwarding(key: &str, value: &str) -> Result<()> {
    sh("/usr/sbin/sysctl", &["-w", &format!("{key}={value}")]).map(|_| ())
}

pub(super) fn restore_forwarding(previous: &[(&str, String)], set: &impl Fn(&str, &str) -> Result<()>) {
    for (key, old) in previous.iter().rev() {
        if old != "1" {
            if let Err(e) = set(key, old) {
                log::warn!("gateway mode: could not restore {key}: {e:#}");
            }
        }
    }
}

pub(super) fn enable_forwarding(mut read: impl FnMut(&str) -> Result<String>, set: &impl Fn(&str, &str) -> Result<()>) -> Result<Vec<(&'static str, String)>> {
    let mut previous = Vec::new();
    for key in ["net.inet.ip.forwarding", "net.inet6.ip6.forwarding"] {
        let result = (|| {
            let old = read(key)?;
            previous.push((key, old.clone()));
            if old != "1" {
                set(key, "1").with_context(|| format!("turn on {key}"))?;
            }
            Ok(())
        })();
        if let Err(error) = result {
            restore_forwarding(&previous, set);
            return Err(error);
        }
    }
    Ok(previous)
}
