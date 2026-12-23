//! The files on this Mac a profile reads: scripts, Map Local answers, rule sets, modules, keys of
//! nodes. The app takes the ones beside the profile into a profile bundle, as without them the
//! profile does not load on another Mac.
//!
//! Read line by line, so a mistake somewhere in the profile hides nothing else in it. The HTTPS
//! decryption CA is left out on purpose: its key must not leave this Mac.

use std::path::{Component, Path};

use serde::Serialize;

use crate::config::{Config, ProxyDef};
use crate::rule::Matcher;
use crate::ruleset::{inline, SetKind};

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct LocalFile {
    /// The section that names it.
    pub section: String,
    /// As the profile writes it.
    pub reference: String,
    /// Where it is, from the profile's folder and with `/`. `None` for a file outside it or named
    /// by a full path, which means nothing on another Mac.
    pub path: Option<String>,
}

/// The files `text`, a profile or node library in `base`, reads, each once. Modules beside the
/// profile are read too: what they name is beside them.
pub fn of(text: &str, base: &Path) -> Vec<LocalFile> {
    let mut found = Vec::new();
    collect(text, "", base, &mut found);
    let mut out: Vec<LocalFile> = Vec::new();
    for file in found {
        let same = |known: &LocalFile| match &file.path {
            Some(path) => known.path.as_ref() == Some(path),
            None => known.reference == file.reference,
        };
        if !out.iter().any(same) {
            out.push(file);
        }
    }
    out
}

/// `folder`: where the text itself is, below `base` (empty, or ending in `/`).
fn collect(text: &str, folder: &str, base: &Path, out: &mut Vec<LocalFile>) {
    let sections = crate::module::split_sections(text);
    let inline_sets: Vec<&str> = sections.iter().filter_map(|(name, _)| inline::section_name(name.as_deref()?)).collect();
    for (name, lines) in &sections {
        let Some(name) = name.as_deref().filter(|name| *name != "MITM") else { continue };
        for line in lines.iter().map(|line| line.trim()).filter(|line| !line.is_empty() && !line.starts_with(['#', ';'])) {
            for reference in references(name, line) {
                if !crate::ruleset::is_file(&reference) || inline_sets.contains(&reference.as_str()) || crate::ruleset::is_builtin(&reference) {
                    continue;
                }
                let path = beside(folder, &reference);
                if let (Some(path), true, true) = (&path, name == "Module", folder.is_empty()) {
                    if let Ok(module) = std::fs::read_to_string(base.join(path)) {
                        let inside = path.rsplit_once('/').map(|(folder, _)| format!("{folder}/")).unwrap_or_default();
                        // A module cannot name modules, so this goes one level down.
                        collect(&module, if inside.is_empty() { "./" } else { &inside }, base, out);
                    }
                }
                out.push(LocalFile { section: name.to_string(), reference, path });
            }
        }
    }
}

/// `reference`, written in a file in `folder`, from the profile's folder. `None` when it is a full
/// path, an address of a file, or leads out of that folder.
fn beside(folder: &str, reference: &str) -> Option<String> {
    if reference.contains("://") || reference.starts_with('~') {
        return None;
    }
    let mut parts: Vec<&str> = Vec::new();
    let whole = if Path::new(reference).is_absolute() { return None } else { format!("{folder}{reference}") };
    for part in Path::new(&whole).components() {
        match part {
            Component::Normal(name) => parts.push(name.to_str()?),
            Component::CurDir => {}
            Component::ParentDir => {
                parts.pop()?;
            }
            Component::RootDir | Component::Prefix(_) => return None,
        }
    }
    (!parts.is_empty()).then(|| parts.join("/"))
}

/// What one line of a section names, files or not.
fn references(section: &str, line: &str) -> Vec<String> {
    // Kept when switched off, where the profile as a whole drops it.
    if section == "Map Local" {
        let file = crate::map_local::MapLocal::parse(line).ok().and_then(|map| map.file);
        return file.map(|file| file.to_string_lossy().into_owned()).into_iter().collect();
    }
    let Ok(cfg) = Config::parse(&format!("[{section}]\n{line}\n")) else { return Vec::new() };
    let mut out: Vec<String> = cfg.scripts.into_iter().map(|script| script.path).collect();
    out.extend(cfg.modules.into_iter().map(|module| module.location));
    out.extend(cfg.providers.into_iter().map(|provider| provider.path));
    out.extend(cfg.general.geosite_db);
    for (_, node) in &cfg.proxies {
        match node.underlying() {
            ProxyDef::Ssh(config) => out.extend(config.paths().cloned()),
            ProxyDef::Masque(config) => out.extend(config.paths().cloned()),
            _ => {}
        }
    }
    let dns = cfg.dns_rules.iter().filter_map(|rule| crate::rule::Rule::parse(&format!("{},DIRECT", rule.matcher)).ok());
    let own = inline::section_name(section).and_then(|_| inline::parse_line(line).ok());
    for matcher in cfg.rules.iter().cloned().chain(dns).map(|rule| rule.matcher).chain(own) {
        rule_sets(&matcher, &mut out);
    }
    out
}

fn rule_sets(matcher: &Matcher, out: &mut Vec<String>) {
    let mut sets = Vec::new();
    matcher.collect_rule_sets(&mut sets);
    // A GEOSITE line names a category; its database is `geosite-db`.
    out.extend(sets.iter().filter(|set| set.geosite_tag.is_none() || set.kind != SetKind::Domains).map(|set| set.source.clone()));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_kind_of_local_file_is_found_and_only_those_beside_the_profile_have_a_path() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-local-files-{}", rand::random::<u64>())));
        std::fs::create_dir_all(dir.join("modules")).unwrap();
        std::fs::write(
            dir.join("modules/m.sgmodule"),
            "#!name=M\n[Script]\nx = type=cron, cronexp=\"* * * * *\", script-path=in-module.js\n[Rule]\nRULE-SET,../shared.list,DIRECT\nRULE-SET,LAN,DIRECT\n",
        )
        .unwrap();
        let text = "[General]\ngeosite-db = geo/site.dat\n[MITM]\nca-key = ca.key\nca-cert = ca.crt\n[Proxy]\nS = ssh, h.example, 22, username=u, private-key=keys/id\n\
            [Subscription]\nLocal = policy-path=nodes.yaml\nWeb = policy-path=https://x.example/s\n[Module]\nM = modules/m.sgmodule, enabled=false\n\
            [Script]\na = type=dns, script-path=./scripts/a.js\noff = type=dns, script-path=scripts/off.js, enabled=false\nweb = type=dns, script-path=https://x.example/w.js\n\
            broken = nonsense\n[Map Local]\n^https://a\\.example/ data-type=file, data=\"map/a b.json\"\n^https://b\\.example/ data=\"text only\"\n\
            ^https://c\\.example/ data-type=file, data=/Users/me/c.json\n[Ruleset Own]\nDOMAIN-SET,in-section.txt\n[Rule]\nRULE-SET,Own,DIRECT\nGEOSITE,cn,DIRECT\n\
            AND,((RULE-SET,lists/x.list),(DEST-PORT,1)),DIRECT\nRULE-SET,../out.list,DIRECT\nRULE-SET,file:///tmp/y.list,DIRECT\n[Host]\nDOMAIN-SET:dns.txt = server:1.1.1.1\n[Rule]\nFINAL,DIRECT\n";
        let files = of(text, &dir);
        let beside: Vec<&str> = files.iter().filter_map(|file| file.path.as_deref()).collect();
        assert_eq!(
            beside,
            [
                "geo/site.dat",
                "keys/id",
                "nodes.yaml",
                "modules/in-module.js",
                "shared.list",
                "modules/m.sgmodule",
                "scripts/a.js",
                "scripts/off.js",
                "map/a b.json",
                "in-section.txt",
                "lists/x.list",
                "dns.txt"
            ]
        );
        let outside: Vec<&str> = files.iter().filter(|file| file.path.is_none()).map(|file| file.reference.as_str()).collect();
        assert_eq!(outside, ["/Users/me/c.json", "../out.list", "file:///tmp/y.list"]);
        assert!(!format!("{files:?}").contains("ca."), "the decryption CA never leaves this Mac");
    }

    #[test]
    fn a_path_stays_inside_the_profiles_folder_or_has_none() {
        for (folder, reference, path) in [
            ("", "a.js", Some("a.js")),
            ("", "./x/../a.js", Some("a.js")),
            ("m/", "../a.js", Some("a.js")),
            ("m/", "../../a.js", None),
            ("", "..", None),
            ("", ".", None),
            ("", "x/../../x/a.js", None),
            ("", "/a.js", None),
            ("m/", "/a.js", None),
            ("", "~/a.js", None),
        ] {
            assert_eq!(beside(folder, reference).as_deref(), path, "{folder} {reference}");
        }
    }
}
