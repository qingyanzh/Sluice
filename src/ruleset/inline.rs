//! `[Ruleset <name>]`: a rule set written in the profile, used as `RULE-SET,<name>`. It may name
//! other sets, which a downloaded list may not: these lines are the profile owner's.

use std::collections::{BTreeMap, HashMap};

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

/// Gives every `RULE-SET,<name>` that names a section that section's rules. Each section is built
/// once and shared: built where it is named, a few sections naming each other several times over
/// would grow with every level.
pub(crate) struct Linker<'a> {
    sections: &'a Sections,
    built: HashMap<&'a str, Built>,
    /// The sections being built, outermost first.
    inside: Vec<&'a str>,
}

#[derive(Clone)]
struct Built {
    set: Arc<RuleSet>,
    /// How many levels it holds, itself included.
    levels: usize,
}

impl<'a> Linker<'a> {
    pub(crate) fn new(sections: &'a Sections) -> Self {
        Linker { sections, built: HashMap::new(), inside: Vec::new() }
    }

    pub(crate) fn link(&mut self, matcher: &mut Matcher) -> Result<()> {
        self.link_noting(matcher, &mut Vec::new())
    }

    /// As `link`; `named` receives the sections this matcher names itself.
    fn link_noting(&mut self, matcher: &mut Matcher, named: &mut Vec<Built>) -> Result<()> {
        match matcher {
            Matcher::And(rules) | Matcher::Or(rules) => rules.iter_mut().try_for_each(|rule| self.link_noting(rule, named)),
            Matcher::Not(rule) => self.link_noting(rule, named),
            Matcher::RuleSet { set, .. } if set.kind == SetKind::Rules && set.inline.is_none() => {
                if let Some((name, lines)) = self.sections.get_key_value(&set.source) {
                    let built = self.section(name, lines)?;
                    *set = built.set.clone();
                    named.push(built);
                }
                Ok(())
            }
            _ => Ok(()),
        }
    }

    fn section(&mut self, name: &'a str, lines: &'a [String]) -> Result<Built> {
        if let Some(built) = self.built.get(name) {
            return Ok(built.clone());
        }
        if self.inside.contains(&name) {
            bail!("[Ruleset {name}] contains itself (through {})", self.inside.join(", "));
        }
        let too_deep = || anyhow!("[Ruleset {name}] is nested more than {DEPTH} levels deep");
        if self.inside.len() >= DEPTH {
            return Err(too_deep());
        }
        self.inside.push(name);
        let mut data = SetData { loaded: true, ..SetData::default() };
        // What it holds, sections inside it included: a reload compares sets by this.
        let mut content = Sha256::new();
        let mut levels = 1;
        for line in lines {
            content.update(line);
            content.update("\n");
            if data.add_rule(without_note(line)) {
                continue;
            }
            let mut matcher = parse_line(line).with_context(|| format!("[Ruleset {name}] {line}"))?;
            let mut named = Vec::new();
            self.link_noting(&mut matcher, &mut named)?;
            for inner in named {
                content.update(inner.set.inline.unwrap_or_default());
                levels = levels.max(inner.levels + 1);
            }
            Arc::make_mut(&mut data.others).push(matcher);
        }
        self.inside.pop();
        // A section built before, from fewer levels up, was not measured from here.
        if levels > DEPTH {
            return Err(too_deep());
        }
        let set = RuleSet::with_inline(name, Some(content.finalize().into()));
        set.record(&Ok((data.len(), "inline".into())));
        *set.data.write() = data;
        let built = Built { set, levels };
        self.built.insert(name, built.clone());
        Ok(built)
    }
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

    /// Seven levels naming the next one six times each: 6^7 paths through eight sections.
    fn fan(last: &str) -> String {
        let name = |level: usize| if level == 0 { "Media".to_string() } else { format!("S{level}") };
        let mut text = String::new();
        for level in 0..7 {
            text += &format!("[Ruleset {}]\n{}", name(level), format!("RULE-SET,{}\n", name(level + 1)).repeat(6));
        }
        text + "[Ruleset S7]\n" + last
    }

    #[tokio::test]
    async fn sections_named_many_times_are_built_and_matched_once() {
        let started = std::time::Instant::now();
        let cfg = config(&fan("PROCESS-NAME,player\nGEOSITE,cn\nGEOIP,CN")).unwrap();
        let router = Router::new(&cfg).unwrap();
        assert_eq!(router.rule_sets().iter().filter(|set| set.inline.is_some()).count(), 8);
        for (host, process, rule) in [("a.test", "player", "RULE-SET,Media"), ("a.test", "x", "FINAL"), ("10.0.0.1", "x", "FINAL")] {
            assert_eq!(crate::dns::bootstrap_with(router.dns(), decide(&router, host, process)).await, rule, "{host} {process}");
        }
        assert!(!router.routes_like(&Router::new(&config(&fan("PROCESS-NAME,other")).unwrap()).unwrap()), "a change at the bottom counts");
        // Following every path takes minutes in a debug build.
        assert!(started.elapsed() < Duration::from_secs(10), "{:?}", started.elapsed());
    }

    /// What a set answered inside a `no-resolve` line says nothing about where it may look names up.
    #[tokio::test]
    async fn an_answer_is_kept_only_for_the_same_lookup_state() {
        let text = "[Host]\nlan.test = 10.1.2.3\n[Ruleset Outer]\nRULE-SET,Lan,no-resolve\nRULE-SET,Lan\n[Ruleset Lan]\nIP-CIDR,10.0.0.0/8\n[Rule]\nRULE-SET,Outer,REJECT\nFINAL,DIRECT\n";
        let router = Router::new(&Config::parse(text).unwrap()).unwrap();
        assert_eq!(crate::dns::bootstrap_with(router.dns(), decide(&router, "lan.test", "x")).await, "RULE-SET,Outer");
    }

    #[test]
    fn depth_counts_from_wherever_a_section_is_named() {
        // Built from the bottom up by the rules' order, so no single walk is ever too deep.
        let sections: String =
            (0..10).map(|n| format!("[Ruleset S{n}]\nDOMAIN,s{n}.test\n{}", if n < 9 { format!("RULE-SET,S{}\n", n + 1) } else { String::new() })).collect();
        let rules: String = (0..10).rev().map(|n| format!("RULE-SET,S{n},REJECT\n")).collect();
        let error = Config::parse(&format!("{sections}[Rule]\n{rules}FINAL,DIRECT\n")).unwrap_err();
        assert!(format!("{error:#}").contains("nested more than"));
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
