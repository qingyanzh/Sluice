//! `[Ruleset <name>]`: a rule set written in the profile, used as `RULE-SET,<name>`. It may name
//! other sets, which a downloaded list may not: these lines are the profile owner's.

use std::collections::BTreeMap;

use super::*;

/// The lines of each section by name, in order; a module's come before the profile's.
pub type Sections = BTreeMap<String, Vec<String>>;

/// Surge's limit; nobody writes more by hand, and matching follows every level.
const DEPTH: usize = 8;

/// The name in a `[Ruleset <name>]` heading.
pub(crate) fn section_name(section: &str) -> Option<&str> {
    let name = section.strip_prefix("Ruleset")?;
    Some(name.trim()).filter(|trimmed| !trimmed.is_empty() && name.starts_with(char::is_whitespace))
}

/// One line of a section, as a matcher: a rule without its policy.
pub(crate) fn parse_line(line: &str) -> Result<Matcher> {
    let fields = crate::rule::split_top(without_note(line));
    Matcher::parse(fields[0], fields.get(1).copied().unwrap_or_default(), fields.get(2..).unwrap_or_default(), false)
}

/// Gives every `RULE-SET,<name>` in `matcher` that names a section that section's rules.
pub(crate) fn link(matcher: &mut Matcher, sections: &Sections) -> Result<()> {
    if sections.is_empty() {
        return Ok(());
    }
    link_inside(matcher, sections, &mut Vec::new())
}

fn link_inside(matcher: &mut Matcher, sections: &Sections, inside: &mut Vec<String>) -> Result<()> {
    match matcher {
        Matcher::And(rules) | Matcher::Or(rules) => rules.iter_mut().try_for_each(|rule| link_inside(rule, sections, inside)),
        Matcher::Not(rule) => link_inside(rule, sections, inside),
        Matcher::RuleSet { set, .. } if set.kind == SetKind::Rules && set.inline.is_none() => {
            if let Some(lines) = sections.get(&set.source) {
                *set = build(&set.source, lines, sections, inside)?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

fn build(name: &str, lines: &[String], sections: &Sections, inside: &mut Vec<String>) -> Result<Arc<RuleSet>> {
    if inside.iter().any(|outer| outer == name) {
        bail!("[Ruleset {name}] contains itself (through {})", inside.join(", "));
    }
    if inside.len() >= DEPTH {
        bail!("[Ruleset {name}] is nested more than {DEPTH} levels deep");
    }
    inside.push(name.to_string());
    let mut data = SetData { loaded: true, ..SetData::default() };
    // What it holds, sections inside it included: a reload compares sets by this.
    let mut content = lines.join("\n");
    for line in lines {
        if data.add_rule(without_note(line)) {
            continue;
        }
        let mut matcher = parse_line(line).with_context(|| format!("[Ruleset {name}] {line}"))?;
        link_inside(&mut matcher, sections, inside)?;
        let mut sets = Vec::new();
        matcher.collect_rule_sets(&mut sets);
        for inner in sets.iter().filter_map(|set| set.inline.as_deref()) {
            content.push('\n');
            content.push_str(inner);
        }
        Arc::make_mut(&mut data.others).push(matcher);
    }
    inside.pop();
    let set = RuleSet::with_inline(name, Some(content.into()));
    set.record(&Ok((data.len(), "inline".into())));
    *set.data.write() = data;
    Ok(set)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Config;
    use crate::router::Router;
    use crate::rule::{ConnInfo, Proto};
    use crate::util::Target;

    fn config(text: &str) -> Result<Config> {
        Config::parse(&format!("{text}\n[Rule]\nRULE-SET,Media,REJECT\nAND,((RULE-SET,Ports),(DOMAIN,and.test)),REJECT\nFINAL,DIRECT\n"))
    }

    const SETS: &str = "[Ruleset Media]
DOMAIN-SUFFIX,video.test // note
RULE-SET,Music
RULE-SET,lists/file.list
AND,((RULE-SET,Music),(DEST-PORT,1))
GEOSITE,cn
[Ruleset  Music ]
DOMAIN,music.test
PROCESS-NAME,player
[Ruleset Ports]
DEST-PORT,8000-9000";

    async fn decide(router: &Router, host: &str, process: &str) -> String {
        let ctx = ConnInfo::new(Proto::Tcp, None, None, 0).with_process(process);
        router.decide_with(&Target::parse_authority(host, 443).unwrap(), &ctx).await.unwrap().rule
    }

    #[tokio::test]
    async fn a_section_is_a_rule_set_and_may_name_others() {
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-inline-{}", rand::random::<u64>())));
        std::fs::create_dir_all(dir.join("lists")).unwrap();
        std::fs::write(dir.join("lists/file.list"), "DOMAIN,file.test\n").unwrap();
        let router = Router::new(&config(SETS).unwrap()).unwrap();
        let sets = router.rule_sets();
        let of = |source: &str| sets.iter().find(|set| set.source == source).unwrap_or_else(|| panic!("{source}")).clone();
        // The file inside is loaded like any other; the sections are here without loading.
        for name in ["lists/file.list", "Media", "Music"] {
            load(&of(name), &dir, Duration::ZERO).await.unwrap();
        }
        assert_eq!(of("Media").status.lock().from.as_deref(), Some("inline"));
        assert!(sets.iter().any(|set| set.geosite_tag.as_deref() == Some("cn")), "its GEOSITE line reads the database too");
        for (host, process, rule) in [
            ("a.video.test", "x", "RULE-SET,Media"),
            ("music.test", "x", "RULE-SET,Media"),
            ("other.test", "Player", "RULE-SET,Media"),
            ("file.test", "x", "RULE-SET,Media"),
            ("and.test:8080", "x", "AND,((RULE-SET,Ports),(DOMAIN,and.test))"),
            ("and.test", "x", "FINAL"),
        ] {
            assert_eq!(decide(&router, host, process).await, rule, "{host}");
        }
    }

    #[test]
    fn mistakes_name_the_line_or_the_loop() {
        let error = |text: &str| format!("{:#}", config(text).unwrap_err());
        assert!(error("[Ruleset Media]\nDOMAIN,a.test\nDEVICE-NAME,Kids").contains("line 3"));
        assert!(error("[Ruleset Media]\nFINAL").contains("line 2"));
        assert!(error("[Ruleset]\nDOMAIN,a.test").contains("unsupported section"));
        assert!(error("[Ruleset Media]\nRULE-SET,B\n[Ruleset B]\nRULE-SET,Media").contains("contains itself"));
        let deep: String = (0..10).map(|n| format!("[Ruleset {}]\nRULE-SET,S{}\n", if n == 0 { "Media".into() } else { format!("S{n}") }, n + 1)).collect();
        assert!(error(&deep).contains("nested more than"));
    }

    /// The guard's reroute after a reload looks at this: an edited section is another rule.
    #[test]
    fn an_edited_section_makes_the_rule_a_different_one() {
        let router = |sets: &str| Router::new(&config(sets).unwrap()).unwrap();
        assert!(router(SETS).routes_like(&router(SETS)));
        assert!(!router(SETS).routes_like(&router(&SETS.replace("DOMAIN,music.test", "DOMAIN,other.test"))), "even inside another section");
    }

    #[tokio::test]
    async fn no_resolve_on_the_set_holds_for_every_line() {
        let text = |option: &str| {
            format!("[Host]\nlan.test = 10.1.2.3\n[Ruleset Lan]\nRULE-SET,Inner\n[Ruleset Inner]\nIP-CIDR,10.0.0.0/8\n[Rule]\nRULE-SET,Lan,REJECT{option}\nFINAL,DIRECT\n")
        };
        for (option, rule) in [("", "RULE-SET,Lan"), (",no-resolve", "FINAL")] {
            let router = Router::new(&Config::parse(&text(option)).unwrap()).unwrap();
            assert_eq!(crate::dns::bootstrap_with(router.dns(), decide(&router, "lan.test", "x")).await, rule);
            assert_eq!(decide(&router, "10.1.2.3", "x").await, "RULE-SET,Lan", "an address needs no lookup");
        }
    }
}
