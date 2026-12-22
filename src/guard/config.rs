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

/// The values of a comma list, as they are written.
fn values(v: &str) -> impl Iterator<Item = &str> {
    v.split(',').map(str::trim).filter(|s| !s.is_empty())
}

impl GuardConfig {
    /// One line of the section: `name = parameters`, or one of its own options.
    pub fn set(&mut self, line: &str) -> Result<()> {
        let (name, value) = line.split_once('=').ok_or_else(|| anyhow!("expected `name = parameters`"))?;
        let (name, value) = (name.trim(), value.trim());
        let option = match name {
            "strict" => &mut self.strict,
            "ech" => &mut self.ech,
            "local-dns" => &mut self.local_dns,
            "block-encrypted-dns" => &mut self.block_encrypted_dns,
            "kill-switch" => &mut self.kill_switch,
            "block-ipv6-bypass" => &mut self.block_ipv6_bypass,
            "block-webrtc-leak" => &mut self.block_webrtc_leak,
            "recheck" => {
                let secs: u64 = value.parse().map_err(|_| anyhow!("bad recheck {value:?}"))?;
                if !(10..=3600).contains(&secs) {
                    bail!("recheck must be 10 to 3600 seconds");
                }
                self.recheck = Duration::from_secs(secs);
                return Ok(());
            }
            _ => return self.add(name, value),
        };
        *option = flag(name, value)?;
        Ok(())
    }

    fn add(&mut self, name: &str, value: &str) -> Result<()> {
        if name.is_empty() || name.contains([',', '"', '=']) {
            bail!("invalid guard name");
        }
        if self.defs.iter().any(|d| d.name == name) {
            bail!("duplicate guard {name:?}");
        }
        self.defs.push(Params::read(name, value)?.guard()?);
        Ok(())
    }
}

/// One guard's `key=value` parameters.
struct Params<'a> {
    name: &'a str,
    given: HashMap<String, String>,
}

impl<'a> Params<'a> {
    const KNOWN: [&'static str; 13] =
        ["apps", "domains", "policy", "expect-ip", "probe", "udp", "ports", "mode", "nodes", "companions", "ips", "teams", "exit-family"];

    fn read(name: &'a str, value: &str) -> Result<Self> {
        let mut given = HashMap::new();
        for part in split_quoted(value) {
            let (k, v) = part.split_once('=').ok_or_else(|| anyhow!("guard {name:?}: expected key=value, got {part:?}"))?;
            if given.insert(k.trim().to_ascii_lowercase(), unquote(v.trim()).to_string()).is_some() {
                bail!("guard {name:?}: duplicate {}", k.trim());
            }
        }
        let mut unknown: Vec<&str> = given.keys().map(String::as_str).filter(|k| !Self::KNOWN.contains(k)).collect();
        unknown.sort_unstable();
        if !unknown.is_empty() {
            bail!("guard {name:?}: unsupported parameter(s): {}", unknown.join(", "));
        }
        Ok(Params { name, given })
    }

    fn guard(&self) -> Result<GuardDef> {
        let name = self.name;
        let apps = items(self.text("apps"));
        let domains = self.hosts("domains", "domain")?;
        let ips = self.networks("ips")?;
        if let Some(net) = ips.iter().find(|n| n.prefix_len() < 8) {
            bail!("guard {name:?}: ips {net} is too wide");
        }
        let teams: Vec<String> = values(self.text("teams")).map(str::to_ascii_uppercase).collect();
        if let Some(bad) = teams.iter().find(|t| t.len() != 10 || !t.bytes().all(|b| b.is_ascii_alphanumeric())) {
            bail!("guard {name:?}: bad team {bad:?}");
        }
        if apps.is_empty() && domains.is_empty() && ips.is_empty() && teams.is_empty() {
            bail!("guard {name:?} needs apps=, domains=, ips= or teams=");
        }
        let companions = self.hosts("companions", "companion")?;
        if !companions.is_empty() && domains.is_empty() {
            bail!("guard {name:?}: companions= follow domains= and need it");
        }
        let (route, nodes) = self.nodes()?;
        let expect = self.expected_exits()?;
        let probe = self.probe()?;
        let udp = match self.given.get("udp").map(String::as_str) {
            None | Some("block") => false,
            Some("allow" | "quic") => true,
            Some(other) => bail!("guard {name:?}: udp must be block, quic or allow, not {other:?}"),
        };
        let ports: Vec<u16> = values(self.text("ports"))
            .map(|p| p.parse().ok().filter(|p| *p > 0).ok_or_else(|| anyhow!("guard {name:?}: bad port {p:?}")))
            .collect::<Result<_>>()?;
        if !ports.is_empty() && apps.is_empty() {
            bail!("guard {name:?}: ports= limits apps= and needs it");
        }
        let family = self.family(&expect)?;
        Ok(GuardDef {
            name: name.to_string(),
            apps,
            domains,
            policy: self.text("policy").to_string(),
            expect,
            probe,
            udp,
            quic_only: self.text("udp") == "quic",
            ports,
            route,
            nodes,
            companions,
            ips,
            teams,
            family,
        })
    }

    /// Empty when not given.
    fn text(&self, key: &str) -> &str {
        self.given.get(key).map_or("", String::as_str)
    }

    /// Domain names, each standing for its subdomains too (`*.` and `.` in front are allowed).
    fn hosts(&self, key: &str, what: &str) -> Result<Vec<String>> {
        let hosts: Vec<String> = items(self.text(key)).iter().map(|d| d.trim_start_matches("*.").trim_start_matches('.').to_string()).collect();
        if let Some(bad) = hosts.iter().find(|d| d.is_empty() || d.contains(['/', ':', ' ', '*'])) {
            bail!("guard {:?}: bad {what} {bad:?}", self.name);
        }
        Ok(hosts)
    }

    /// Networks, or single addresses.
    fn networks(&self, key: &str) -> Result<Vec<ipnet::IpNet>> {
        let network = |s: &str| {
            s.parse::<ipnet::IpNet>().or_else(|_| s.parse::<IpAddr>().map(ipnet::IpNet::from)).map_err(|_| anyhow!("guard {:?}: bad {key} {s:?}", self.name))
        };
        values(self.text(key)).map(network).collect()
    }

    /// Whether the guard routes what it matches, and through which policies or nodes.
    fn nodes(&self) -> Result<(bool, Vec<String>)> {
        let name = self.name;
        let route = match self.given.get("mode").map(String::as_str) {
            None | Some("watch") => false,
            Some("route") => true,
            Some(other) => bail!("guard {name:?}: mode must be watch or route, not {other:?}"),
        };
        let mut nodes: Vec<String> = values(self.text("nodes")).map(String::from).collect();
        if !nodes.is_empty() && !route {
            bail!("guard {name:?}: nodes= needs mode=route");
        }
        let policy = self.text("policy");
        if route && nodes.is_empty() && !policy.is_empty() {
            nodes.push(policy.to_string());
        }
        if route && nodes.is_empty() {
            bail!("guard {name:?}: mode=route needs nodes= (policy groups or nodes to use)");
        }
        Ok((route, nodes))
    }

    fn expected_exits(&self) -> Result<Vec<ipnet::IpNet>> {
        let expect = self.networks("expect-ip")?;
        if expect.is_empty() {
            bail!("guard {:?} needs expect-ip= (an address or range the exit must be in)", self.name);
        }
        if let Some(net) = expect.iter().find(|n| n.prefix_len() == 0) {
            bail!("guard {:?}: expect-ip {net} allows every address", self.name);
        }
        Ok(expect)
    }

    fn probe(&self) -> Result<String> {
        let probe = self.given.get("probe").map_or(DEFAULT_PROBE, String::as_str);
        let uri: http::Uri = probe.parse().with_context(|| format!("guard {:?}: bad probe URL", self.name))?;
        if uri.scheme_str() != Some("https") || uri.host().is_none() {
            bail!("guard {:?}: probe must be an https URL", self.name);
        }
        Ok(probe.to_string())
    }

    fn family(&self, expect: &[ipnet::IpNet]) -> Result<ExitFamily> {
        let name = self.name;
        let family = match self.given.get("exit-family").map(|v| v.to_ascii_lowercase()).as_deref() {
            None | Some("any") => ExitFamily::Any,
            Some("ipv4" | "4") => ExitFamily::V4,
            Some("ipv6" | "6") => ExitFamily::V6,
            Some(other) => bail!("guard {name:?}: exit-family must be ipv4, ipv6 or any, not {other:?}"),
        };
        if family != ExitFamily::Any && !expect.iter().any(|n| family.admits(&n.addr())) {
            bail!("guard {name:?}: exit-family={} but expect-ip has no {} address", family.name(), family.name());
        }
        Ok(family)
    }
}
