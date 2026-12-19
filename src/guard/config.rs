//! Reads the `[Egress Guard]` section.

use super::*;

fn flag(name: &str, value: &str) -> Result<bool> {
    match value {
        "true" | "1" => Ok(true),
        "false" | "0" => Ok(false),
        _ => bail!("{name} must be true or false"),
    }
}

/// Splits on commas outside double quotes.
fn split_quoted(s: &str) -> Vec<&str> {
    let (mut out, mut quoted, mut start) = (Vec::new(), false, 0);
    for (i, c) in s.char_indices() {
        match c {
            '"' => quoted = !quoted,
            ',' if !quoted => {
                out.push(s[start..i].trim());
                start = i + 1;
            }
            _ => {}
        }
    }
    out.push(s[start..].trim());
    out.into_iter().filter(|p| !p.is_empty()).collect()
}

fn unquote(s: &str) -> &str {
    s.strip_prefix('"').and_then(|s| s.strip_suffix('"')).unwrap_or(s)
}

fn items(v: &str) -> Vec<String> {
    v.split(',').map(|s| s.trim().to_ascii_lowercase()).filter(|s| !s.is_empty()).collect()
}

impl GuardConfig {
    /// One line of the section: `strict = …`, `recheck = …`, or a guard.
    pub fn set(&mut self, line: &str) -> Result<()> {
        let (name, value) = line.split_once('=').ok_or_else(|| anyhow!("expected `name = parameters`"))?;
        let (name, value) = (name.trim(), value.trim());
        match name {
            "strict" => {
                self.strict = flag(name, value)?;
                return Ok(());
            }
            "ech" => {
                self.ech = flag(name, value)?;
                return Ok(());
            }
            "local-dns" => {
                self.local_dns = flag(name, value)?;
                return Ok(());
            }
            "block-encrypted-dns" => {
                self.block_encrypted_dns = flag(name, value)?;
                return Ok(());
            }
            "kill-switch" => {
                self.kill_switch = flag(name, value)?;
                return Ok(());
            }
            "block-ipv6-bypass" => {
                self.block_ipv6_bypass = flag(name, value)?;
                return Ok(());
            }
            "block-webrtc-leak" => {
                self.block_webrtc_leak = flag(name, value)?;
                return Ok(());
            }
            "recheck" => {
                let secs: u64 = value.parse().map_err(|_| anyhow!("bad recheck {value:?}"))?;
                if !(10..=3600).contains(&secs) {
                    bail!("recheck must be 10 to 3600 seconds");
                }
                self.recheck = Duration::from_secs(secs);
                return Ok(());
            }
            _ => {}
        }
        if name.is_empty() || name.contains([',', '"', '=']) {
            bail!("invalid guard name");
        }
        if self.defs.iter().any(|d| d.name == name) {
            bail!("duplicate guard {name:?}");
        }
        let mut params = HashMap::new();
        for part in split_quoted(value) {
            let (k, v) = part.split_once('=').ok_or_else(|| anyhow!("guard {name:?}: expected key=value, got {part:?}"))?;
            if params.insert(k.trim().to_ascii_lowercase(), unquote(v.trim()).to_string()).is_some() {
                bail!("guard {name:?}: duplicate {}", k.trim());
            }
        }
        let supported = ["apps", "domains", "policy", "expect-ip", "probe", "udp", "ports", "mode", "nodes", "companions", "ips", "teams", "exit-family"];
        let mut unknown: Vec<&str> = params.keys().map(String::as_str).filter(|k| !supported.contains(k)).collect();
        unknown.sort_unstable();
        if !unknown.is_empty() {
            bail!("guard {name:?}: unsupported parameter(s): {}", unknown.join(", "));
        }
        let apps = params.get("apps").map(|v| items(v)).unwrap_or_default();
        let domains: Vec<String> = params
            .get("domains")
            .map(|v| items(v))
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string())
            .collect();
        if let Some(bad) = domains.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) {
            bail!("guard {name:?}: bad domain {bad:?}");
        }
        let ips = params
            .get("ips")
            .map(|v| {
                v.split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| {
                        s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {name:?}: bad ips {s:?}"))
                    })
                    .collect::<Result<Vec<_>>>()
            })
            .transpose()?
            .unwrap_or_default();
        if let Some(net) = ips.iter().find(|n| n.prefix_len() < 8) {
            bail!("guard {name:?}: ips {net} is too wide");
        }
        let teams: Vec<String> =
            params.get("teams").map(|v| v.split(',').map(|t| t.trim().to_ascii_uppercase()).filter(|t| !t.is_empty()).collect()).unwrap_or_default();
        if let Some(bad) = teams.iter().find(|t| t.len() != 10 || !t.bytes().all(|b| b.is_ascii_alphanumeric())) {
            bail!("guard {name:?}: bad team {bad:?}");
        }
        if apps.is_empty() && domains.is_empty() && ips.is_empty() && teams.is_empty() {
            bail!("guard {name:?} needs apps=, domains=, ips= or teams=");
        }
        let companions: Vec<String> = params
            .get("companions")
            .map(|v| items(v))
            .unwrap_or_default()
            .into_iter()
            .map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string())
            .collect();
        if let Some(bad) = companions.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) {
            bail!("guard {name:?}: bad companion {bad:?}");
        }
        if !companions.is_empty() && domains.is_empty() {
            bail!("guard {name:?}: companions= follow domains= and need it");
        }
        let route = match params.get("mode").map(String::as_str) {
            None | Some("watch") => false,
            Some("route") => true,
            Some(other) => bail!("guard {name:?}: mode must be watch or route, not {other:?}"),
        };
        let policy = params.get("policy").cloned().unwrap_or_default();
        let mut nodes: Vec<String> =
            params.get("nodes").map(|v| v.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from).collect()).unwrap_or_default();
        if !nodes.is_empty() && !route {
            bail!("guard {name:?}: nodes= needs mode=route");
        }
        if route && nodes.is_empty() && !policy.is_empty() {
            nodes.push(policy.clone());
        }
        if route && nodes.is_empty() {
            bail!("guard {name:?}: mode=route needs nodes= (policy groups or nodes to use)");
        }
        let expect = params
            .get("expect-ip")
            .map(|v| {
                v.split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|s| {
                        s.parse::<ipnet::IpNet>()
                            .or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from))
                            .map_err(|_| anyhow!("guard {name:?}: bad expect-ip {s:?}"))
                    })
                    .collect::<Result<Vec<_>>>()
            })
            .transpose()?
            .unwrap_or_default();
        if expect.is_empty() {
            bail!("guard {name:?} needs expect-ip= (an address or range the exit must be in)");
        }
        if let Some(net) = expect.iter().find(|n| n.prefix_len() == 0) {
            bail!("guard {name:?}: expect-ip {net} allows every address");
        }
        let probe = params.get("probe").cloned().unwrap_or_else(|| DEFAULT_PROBE.to_string());
        let uri: http::Uri = probe.parse().with_context(|| format!("guard {name:?}: bad probe URL"))?;
        if uri.scheme_str() != Some("https") || uri.host().is_none() {
            bail!("guard {name:?}: probe must be an https URL");
        }
        let udp = match params.get("udp").map(String::as_str) {
            None | Some("block") => false,
            Some("allow" | "quic") => true,
            Some(other) => bail!("guard {name:?}: udp must be block, quic or allow, not {other:?}"),
        };
        let quic_only = params.get("udp").is_some_and(|mode| mode == "quic");
        let ports = params
            .get("ports")
            .map(|v| {
                v.split(',')
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(|p| p.parse::<u16>().ok().filter(|p| *p > 0).ok_or_else(|| anyhow!("guard {name:?}: bad port {p:?}")))
                    .collect::<Result<Vec<_>>>()
            })
            .transpose()?
            .unwrap_or_default();
        if !ports.is_empty() && apps.is_empty() {
            bail!("guard {name:?}: ports= limits apps= and needs it");
        }
        let family = match params.get("exit-family").map(|v| v.to_ascii_lowercase()).as_deref() {
            None | Some("any") => ExitFamily::Any,
            Some("ipv4" | "4") => ExitFamily::V4,
            Some("ipv6" | "6") => ExitFamily::V6,
            Some(other) => bail!("guard {name:?}: exit-family must be ipv4, ipv6 or any, not {other:?}"),
        };
        if family != ExitFamily::Any && !expect.iter().any(|n| family.admits(&n.addr())) {
            bail!("guard {name:?}: exit-family={} but expect-ip has no {} address", family.name(), family.name());
        }
        self.defs.push(GuardDef {
            name: name.to_string(),
            apps,
            domains,
            policy,
            expect,
            probe,
            udp,
            quic_only,
            ports,
            route,
            nodes,
            companions,
            ips,
            teams,
            family,
        });
        Ok(())
    }
}
