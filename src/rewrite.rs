//! `[URL Rewrite]`, `[Header Rewrite]` and `[Body Rewrite]`: INI-style HTTP rewriting,
//! applied to plain HTTP and to HTTPS that [`mitm`](crate::mitm) decrypts.
//!
//! ```text
//! [URL Rewrite]
//! ^https?://old\.example\.com/(.*) https://new.example.com/$1 302    # 302 | 307 | reject | header
//! # without a type: header
//! [Header Rewrite]
//! http-request ^https://example\.com/ header-add X-Sluice yes        # header-add | header-del | header-replace
//! http-response ^https://example\.com/ header-del Server
//! ^https://example\.com/ header-replace-regex User-Agent "Safari/(\d+)" Chrome/$1
//! [Body Rewrite]
//! http-response ^https://example\.com/ "Example Domain" "Sluice Domain"
//! http-response-jq ^https://example\.com/api 'del(.ads)'
//! ```
//!
//! An entry written after `enabled=false` is kept and checked but not used. The switch leads the
//! line because a header's value runs to the end of it; `[Map Local]`, whose entries have named
//! options, takes `enabled=false` as one of them, as scripts and modules do.

use anyhow::{anyhow, bail, Result};
use http::{HeaderMap, HeaderName, HeaderValue};
use regex::Regex;

/// An entry as the profile writes it, which is how a record or a test names it, and its switch.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Entry {
    pub line: String,
    pub enabled: bool,
}

impl Entry {
    /// Takes a leading `enabled=true|false` off `line`.
    fn split(line: &str) -> (Self, &str) {
        let word = line.split_whitespace().next().unwrap_or_default();
        let (enabled, rest) = match word.strip_prefix("enabled=") {
            Some("false") => (false, line.trim_start()[word.len()..].trim_start()),
            Some("true") => (true, line.trim_start()[word.len()..].trim_start()),
            _ => (true, line),
        };
        (Entry { line: line.to_string(), enabled }, rest)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum UrlAction {
    Found,
    TempRedirect,
    Reject(Rejection),
    /// Rewrite the request URL in place and send it on.
    Header,
}

#[derive(Debug, Clone)]
pub struct UrlRewrite {
    pub entry: Entry,
    pub re: Regex,
    pub replacement: String,
    pub action: UrlAction,
}

#[derive(Debug, Clone)]
pub enum HeaderOp {
    Add(String, String),
    Del(String),
    Replace(String, String),
    /// Every match in the header's value.
    ReplaceRegex(String, Regex, String),
}

#[derive(Debug, Clone)]
pub struct HeaderRewrite {
    pub entry: Entry,
    pub response: bool,
    pub re: Regex,
    pub op: HeaderOp,
}

#[derive(Debug, Clone)]
pub struct BodyRewrite {
    pub entry: Entry,
    pub response: bool,
    pub re: Regex,
    pub op: BodyOp,
    /// When a body it could not change was last logged; a page may send hundreds of them.
    logged: std::sync::Arc<parking_lot::Mutex<Option<std::time::Instant>>>,
}

/// How often one entry's failures are logged.
const LOG_EVERY: std::time::Duration = std::time::Duration::from_secs(600);

#[derive(Debug, Clone)]
pub enum BodyOp {
    Replace(Vec<(Regex, String)>),
    /// A jq filter over a JSON body (`crate::script::jq`).
    Jq(String),
}

#[derive(Debug, Default, Clone)]
pub struct Rewrites {
    pub url: Vec<UrlRewrite>,
    pub header: Vec<HeaderRewrite>,
    pub body: Vec<BodyRewrite>,
    pub local: Vec<crate::map_local::MapLocal>,
}

/// How a rejected request is answered. Some apps retry or show an error on a failed
/// request but give up quietly on an empty one, so a rejection can answer with one.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Rejection {
    /// `reject`: 404 with no body.
    NotFound,
    /// `reject-200`: 200 with no body.
    Empty,
    /// `reject-img`: a transparent 1×1 GIF.
    Image,
    /// `reject-dict`: the JSON object `{}`.
    Dict,
    /// `reject-array`: the JSON array `[]`.
    Array,
}

impl Rejection {
    /// A transparent 1×1 GIF.
    pub const GIF: &'static [u8] =
        b"GIF89a\x01\x00\x01\x00\x80\x00\x00\x00\x00\x00\xff\xff\xff!\xf9\x04\x01\x00\x00\x00\x00,\x00\x00\x00\x00\x01\x00\x01\x00\x00\x02\x02D\x01\x00;";

    fn parse(kind: &str) -> Option<Self> {
        Some(match kind {
            "reject" => Self::NotFound,
            "reject-200" => Self::Empty,
            "reject-img" => Self::Image,
            "reject-dict" => Self::Dict,
            "reject-array" => Self::Array,
            _ => return None,
        })
    }

    /// Status, content type and body of the answer.
    pub fn response(self) -> (u16, Option<&'static str>, &'static [u8]) {
        match self {
            Self::NotFound => (404, None, b""),
            Self::Empty => (200, None, b""),
            Self::Image => (200, Some("image/gif"), Self::GIF),
            Self::Dict => (200, Some("application/json"), b"{}"),
            Self::Array => (200, Some("application/json"), b"[]"),
        }
    }
}

/// What a URL rewrite decided for a request.
#[derive(Debug, PartialEq, Eq)]
pub enum UrlOutcome {
    Pass,
    Redirect(u16, String),
    Reject(Rejection),
    Rewritten(String),
}

/// Splits on whitespace, keeping `"double quoted"` runs (with `\"` escapes) as one token.
pub fn tokens(line: &str) -> Result<Vec<String>> {
    let mut out = Vec::new();
    let mut chars = line.chars().peekable();
    while let Some(&c) = chars.peek() {
        if c.is_whitespace() {
            chars.next();
            continue;
        }
        let mut tok = String::new();
        if c == '"' {
            chars.next();
            loop {
                match chars.next() {
                    Some('\\') if chars.peek() == Some(&'"') => tok.push(chars.next().unwrap()),
                    Some('"') => break,
                    Some(c) => tok.push(c),
                    None => bail!("unterminated quote"),
                }
            }
        } else {
            while let Some(&c) = chars.peek() {
                if c.is_whitespace() {
                    break;
                }
                tok.push(c);
                chars.next();
            }
        }
        out.push(tok);
    }
    Ok(out)
}

fn regex(s: &str) -> Result<Regex> {
    Regex::new(s).map_err(|e| anyhow!("bad regex {s:?}: {e}"))
}

/// Strips an optional leading `http-request` / `http-response`; returns whether it was a response.
fn direction(t: &mut Vec<String>) -> bool {
    match t.first().map(String::as_str) {
        Some("http-response") => {
            t.remove(0);
            true
        }
        Some("http-request") => {
            t.remove(0);
            false
        }
        _ => false,
    }
}

impl UrlRewrite {
    /// What it makes of a URL it matches.
    pub fn outcome(&self, url: &str) -> UrlOutcome {
        let to = self.re.replace(url, self.replacement.as_str()).into_owned();
        match self.action {
            UrlAction::Found => UrlOutcome::Redirect(302, to),
            UrlAction::TempRedirect => UrlOutcome::Redirect(307, to),
            UrlAction::Reject(how) => UrlOutcome::Reject(how),
            UrlAction::Header => UrlOutcome::Rewritten(to),
        }
    }

    pub fn parse(line: &str) -> Result<Self> {
        let (entry, text) = Entry::split(line);
        let t = tokens(text)?;
        let (re, replacement, kind) = match t.as_slice() {
            [re, replacement, kind] => (re, replacement, kind.as_str()),
            // Surge's default. Only an address can be meant: `^x reject` has forgotten something.
            [re, replacement] if replacement.contains("://") || replacement.contains('$') => (re, replacement, "header"),
            _ => bail!("expected `regex replacement [header|302|307|reject]`"),
        };
        let kind = kind.to_ascii_lowercase();
        let action = match kind.as_str() {
            "302" => UrlAction::Found,
            "307" => UrlAction::TempRedirect,
            "header" => UrlAction::Header,
            k => match Rejection::parse(k) {
                Some(r) => UrlAction::Reject(r),
                None => bail!("unknown URL rewrite type {k:?} (302, 307, header, reject, reject-200, reject-img, reject-dict or reject-array)"),
            },
        };
        Ok(UrlRewrite { entry, re: regex(re)?, replacement: replacement.clone(), action })
    }
}

impl HeaderOp {
    pub fn apply(&self, headers: &mut HeaderMap) {
        let pair = |n: &str, v: &str| Some((HeaderName::from_bytes(n.as_bytes()).ok()?, HeaderValue::from_str(v).ok()?));
        match self {
            HeaderOp::Add(n, v) => {
                if let Some((n, v)) = pair(n, v) {
                    headers.append(n, v);
                }
            }
            HeaderOp::Del(n) => {
                headers.remove(n.as_str());
            }
            HeaderOp::ReplaceRegex(n, re, to) => {
                if let Ok(http::header::Entry::Occupied(mut values)) = headers.try_entry(n) {
                    for value in values.iter_mut() {
                        let next = value.to_str().ok().map(|text| re.replace_all(text, to.as_str()).into_owned());
                        if let Some(next) = next.and_then(|text| HeaderValue::from_str(&text).ok()) {
                            *value = next;
                        }
                    }
                }
            }
            HeaderOp::Replace(n, v) => {
                if let Some((n, v)) = pair(n, v).filter(|(n, _)| headers.contains_key(n)) {
                    headers.insert(n, v);
                }
            }
        }
    }
}

impl HeaderRewrite {
    pub fn parse(line: &str) -> Result<Self> {
        let (entry, text) = Entry::split(line);
        let mut t = tokens(text)?;
        let response = direction(&mut t);
        if t.len() < 3 {
            bail!("expected `[http-request|http-response] regex header-add|header-del|header-replace|header-replace-regex name [value]`");
        }
        let (re, op, name) = (regex(&t[0])?, t[1].to_ascii_lowercase(), t[2].clone());
        HeaderName::from_bytes(name.as_bytes()).map_err(|_| anyhow!("bad header name {name:?}"))?;
        let value = t[3..].join(" ");
        let op = match op.as_str() {
            "header-add" => HeaderOp::Add(name, value),
            "header-del" => HeaderOp::Del(name),
            "header-replace" => HeaderOp::Replace(name, value),
            "header-replace-regex" => {
                let pattern = t.get(3).ok_or_else(|| anyhow!("header-replace-regex needs a pattern"))?;
                HeaderOp::ReplaceRegex(name, regex(pattern)?, t[4..].join(" "))
            }
            o => bail!("unknown header operation {o:?}"),
        };
        if let HeaderOp::Add(_, v) | HeaderOp::Replace(_, v) | HeaderOp::ReplaceRegex(_, _, v) = &op {
            HeaderValue::from_str(v).map_err(|_| anyhow!("bad header value {v:?}"))?;
        }
        Ok(HeaderRewrite { entry, response, re, op })
    }
}

impl BodyRewrite {
    pub fn parse(line: &str) -> Result<Self> {
        let (entry, text) = Entry::split(line);
        let word = text.split_whitespace().next().unwrap_or_default();
        if let "http-request-jq" | "http-response-jq" = word {
            // The filter is the rest of the line, its own quotes and spaces included.
            let rest = text.trim_start()[word.len()..].trim_start();
            let (pattern, filter) = rest.split_once(char::is_whitespace).ok_or_else(|| anyhow!("expected `{word} url-regex 'filter'`"))?;
            let filter = unquoted(filter.trim())?;
            crate::script::jq::check(&filter)?;
            return Ok(BodyRewrite {
                entry,
                response: word == "http-response-jq",
                re: regex(&tokens(pattern)?.concat())?,
                op: BodyOp::Jq(filter),
                logged: Default::default(),
            });
        }
        let mut t = tokens(text)?;
        let response = direction(&mut t);
        if t.len() < 3 || t.len() % 2 == 0 {
            bail!("expected `http-request|http-response url-regex pattern replacement [pattern replacement...]`");
        }
        let pairs = t[1..].chunks(2).map(|p| Ok((regex(&p[0])?, p[1].clone()))).collect::<Result<_>>()?;
        Ok(BodyRewrite { entry, response, re: regex(&t[0])?, op: BodyOp::Replace(pairs), logged: Default::default() })
    }

    /// What to log of a body it left as it was, unless it was said a moment ago. Only the host: the
    /// address may carry a token, and a filter's error repeats what the body holds.
    fn skipped(&self, url: &str) -> Option<String> {
        let mut logged = self.logged.lock();
        if logged.is_some_and(|at| at.elapsed() < LOG_EVERY) {
            return None;
        }
        *logged = Some(std::time::Instant::now());
        let host = url.parse::<http::Uri>().ok().and_then(|uri| uri.host().map(str::to_string)).unwrap_or_default();
        Some(format!("[Body Rewrite] {}: could not change a body of {host}; it goes on as it was", self.entry.line))
    }

    /// The body after this entry, or why it is left as it was.
    pub async fn apply(&self, scripts: &crate::script::ScriptHost, text: &str) -> Result<String> {
        match &self.op {
            BodyOp::Replace(pairs) => pairs.iter().try_fold(text.to_string(), |text, (re, to)| replace_all(re, &text, to)),
            BodyOp::Jq(filter) => Ok(scripts.jq(filter, text).await?.unwrap_or_else(|| text.to_string())),
        }
    }
}

/// Largest body a replacement may make. Bodies of up to 8 MB are rewritten, and a few pairs that
/// each double every character would otherwise take all the memory there is.
const MAX_REPLACED: usize = 32 << 20;

/// `to` in pieces that name one group at most, so that expanding one adds no more than a match.
fn expansion_steps(to: &str) -> Vec<&str> {
    let mut steps = Vec::new();
    let (mut start, mut at) = (0, 0);
    while let Some(found) = to[at..].find('$') {
        let dollar = at + found;
        let after = &to[dollar + 1..];
        if dollar > start {
            steps.push(&to[start..dollar]);
        }
        start = dollar;
        // `$$` is one dollar, and what is in braces is a name whatever it contains.
        at = dollar
            + 1
            + if after.starts_with('$') {
                1
            } else if after.starts_with('{') {
                after.find('}').unwrap_or(0)
            } else {
                0
            };
    }
    steps.push(&to[start..]);
    steps
}

/// As `Regex::replace_all`, but a result over `MAX_REPLACED` is an error.
fn replace_all(re: &regex::Regex, text: &str, to: &str) -> Result<String> {
    let steps = expansion_steps(to);
    let mut out = String::new();
    let mut end = 0;
    for found in re.captures_iter(text) {
        let whole = found.get(0).expect("the whole match");
        out.push_str(&text[end..whole.start()]);
        end = whole.end();
        // Step by step: one match of the whole body, named a hundred times, is a hundred bodies.
        for step in &steps {
            found.expand(step, &mut out);
            if out.len() + (text.len() - end) > MAX_REPLACED {
                bail!("the replaced body would be over {} MB", MAX_REPLACED >> 20);
            }
        }
    }
    out.push_str(&text[end..]);
    Ok(out)
}

/// A filter without the quotes around it: single ones keep what is inside, double ones escape `\"`.
fn unquoted(filter: &str) -> Result<String> {
    if let Some(inner) = filter.strip_prefix('\'').and_then(|f| f.strip_suffix('\'')) {
        return Ok(inner.to_string());
    }
    if filter.len() > 1 && filter.starts_with('"') && filter.ends_with('"') {
        if let [whole] = tokens(filter)?.as_slice() {
            return Ok(whole.clone());
        }
    }
    Ok(filter.to_string())
}

impl Rewrites {
    pub fn is_empty(&self) -> bool {
        self.url.is_empty() && self.header.is_empty() && self.body.is_empty() && self.local.is_empty()
    }

    /// The `[URL Rewrite]` entries that match, in order. The first decides.
    pub fn url_matches<'a, 'u>(&'a self, url: &'u str) -> impl Iterator<Item = &'a UrlRewrite> + use<'a, 'u> {
        self.url.iter().filter(move |r| r.re.is_match(url))
    }

    pub fn rewrite_url(&self, url: &str) -> UrlOutcome {
        self.url_matches(url).next().map_or(UrlOutcome::Pass, |r| r.outcome(url))
    }

    /// The `[Map Local]` entries that match, in order. The first answers.
    pub fn local_matches<'a, 'u>(&'a self, url: &'u str) -> impl Iterator<Item = &'a crate::map_local::MapLocal> + use<'a, 'u> {
        self.local.iter().filter(move |map| map.matches(url))
    }

    /// The header rewrites that apply in this direction, in order.
    pub fn header_matches<'a, 'u>(&'a self, response: bool, url: &'u str) -> impl Iterator<Item = &'a HeaderRewrite> + use<'a, 'u> {
        self.header.iter().filter(move |r| r.response == response && r.re.is_match(url))
    }

    /// Applies every matching header rewrite for this direction, in order.
    pub fn rewrite_headers(&self, response: bool, url: &str, headers: &mut HeaderMap) {
        self.header_matches(response, url).for_each(|r| r.op.apply(headers));
    }

    /// The body rewrites that apply in this direction, in order.
    pub fn body_matches<'a, 'u>(&'a self, response: bool, url: &'u str) -> impl Iterator<Item = &'a BodyRewrite> + use<'a, 'u> {
        self.body.iter().filter(move |r| r.response == response && r.re.is_match(url))
    }

    pub fn has_body(&self, response: bool, url: &str) -> bool {
        self.body_matches(response, url).next().is_some()
    }

    /// The body after every entry that applies, in order. One that is not text is left alone.
    pub async fn rewrite_body(&self, scripts: &crate::script::ScriptHost, response: bool, url: &str, body: Vec<u8>) -> Vec<u8> {
        let mut text = match String::from_utf8(body) {
            Ok(text) => text,
            Err(binary) => return binary.into_bytes(),
        };
        for r in self.body_matches(response, url) {
            match r.apply(scripts, &text).await {
                Ok(next) => text = next,
                Err(_) => {
                    if let Some(message) = r.skipped(url) {
                        log::warn!("{message}");
                    }
                }
            }
        }
        text.into_bytes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_replacement_that_multiplies_the_body_is_refused() {
        let every = regex::Regex::new(".").unwrap();
        assert_eq!(replace_all(&every, "ab", "$0$0-").unwrap(), "aa-bb-");
        assert_eq!(replace_all(&regex::Regex::new("x").unwrap(), "ab", "y").unwrap(), "ab");
        assert_eq!(replace_all(&regex::Regex::new("$").unwrap(), "ab", "!").unwrap(), "ab!");
        assert!(replace_all(&every, &"a".repeat(1 << 20), &"$0".repeat(64)).is_err());
    }

    #[test]
    fn one_match_expands_in_steps_that_mean_the_same() {
        let re = regex::Regex::new("(?s)^(?P<all>.*)$").unwrap();
        for to in ["", "$", "$$", "a$$1b", "$0$1$all", "${all}x${a$b}$9", "${open$1", "é$1é$$$0", "$1x${1}x", "$$$$1", "$ $1 {$0}"] {
            assert_eq!(replace_all(&re, "text", to).unwrap(), re.replace_all("text", to), "{to}");
            assert!(expansion_steps(to).iter().all(|step| step.matches('$').count() <= 1 || step.contains("$$") || step.contains("${")), "{to}");
        }
        // Expanded whole, this one match would first take a hundred times the body.
        let steps = expansion_steps("$0$1-$all").len();
        assert_eq!(steps, 3);
        assert!(replace_all(&re, &"a".repeat(1 << 20), &"$0".repeat(100)).is_err());
    }

    #[test]
    fn a_body_left_alone_is_logged_once_without_its_address() {
        let entry = BodyRewrite::parse("http-response-jq ^https://a .b").unwrap();
        let message = entry.skipped("https://user:pw@a.test:8443/link/SECRET?token=SECRET").unwrap();
        assert!(message.contains("http-response-jq ^https://a .b") && message.contains("of a.test;"), "{message}");
        assert!(!message.contains("SECRET") && !message.contains("pw") && !message.contains("8443/"), "{message}");
        assert_eq!(entry.clone().skipped("https://a.test/other"), None, "every connection's copy of the entry counts together");
    }

    #[test]
    fn tokenizes_quotes() {
        assert_eq!(tokens(r#"a  "b c" "d\"e" f"#).unwrap(), ["a", "b c", "d\"e", "f"]);
        assert!(tokens("\"open").is_err());
    }

    #[test]
    fn rejections_answer_with_an_empty_response_of_the_chosen_kind() {
        for (kind, rejection, status, body) in [
            ("reject", Rejection::NotFound, 404, &b""[..]),
            ("REJECT-200", Rejection::Empty, 200, b""),
            ("reject-img", Rejection::Image, 200, Rejection::GIF),
            ("reject-dict", Rejection::Dict, 200, b"{}"),
            ("reject-array", Rejection::Array, 200, b"[]"),
        ] {
            let rw = Rewrites { url: vec![UrlRewrite::parse(&format!(r"^https://ads\. _ {kind}")).unwrap()], ..Default::default() };
            assert_eq!(rw.rewrite_url("https://ads.example/track"), UrlOutcome::Reject(rejection), "{kind}");
            let (s, _, b) = rejection.response();
            assert_eq!((s, b), (status, body), "{kind}");
        }
        assert_eq!(Rejection::GIF.len(), 43);
        assert!(UrlRewrite::parse(r"^https://ads\. _ reject-tinygif").is_err());
    }

    #[test]
    fn url_rewrites() {
        let rw = Rewrites {
            url: vec![
                UrlRewrite::parse(r"^https?://old\.test/(.*) https://new.test/$1 302").unwrap(),
                UrlRewrite::parse(r"^https://t\.test/ https://t2.test/ 307").unwrap(),
                UrlRewrite::parse(r"^https?://ads\. _ reject").unwrap(),
                UrlRewrite::parse(r"^http://h\.test/(.*) http://h2.test/v2/$1 header").unwrap(),
            ],
            ..Default::default()
        };
        assert_eq!(rw.rewrite_url("https://old.test/a?b=1"), UrlOutcome::Redirect(302, "https://new.test/a?b=1".into()));
        assert_eq!(rw.rewrite_url("https://t.test/x"), UrlOutcome::Redirect(307, "https://t2.test/x".into()));
        assert_eq!(rw.rewrite_url("http://ads.x.com/"), UrlOutcome::Reject(Rejection::NotFound));
        assert_eq!(rw.rewrite_url("http://h.test/p"), UrlOutcome::Rewritten("http://h2.test/v2/p".into()));
        assert_eq!(rw.rewrite_url("https://other.test/"), UrlOutcome::Pass);
        assert!(UrlRewrite::parse("^a b 301").is_err());
        assert!(UrlRewrite::parse("^a b").is_err());
    }

    #[test]
    fn header_rewrites() {
        let rw = Rewrites {
            header: vec![
                HeaderRewrite::parse(r"http-request ^https://e\.test/ header-add X-A hello world").unwrap(),
                HeaderRewrite::parse(r"^https://e\.test/ header-del Cookie").unwrap(),
                HeaderRewrite::parse(r"http-request ^https://e\.test/ header-replace User-Agent sluice").unwrap(),
                HeaderRewrite::parse(r"http-request ^https://e\.test/ header-replace X-Absent v").unwrap(),
                HeaderRewrite::parse(r"http-response ^https://e\.test/ header-del Server").unwrap(),
            ],
            ..Default::default()
        };
        let mut h = HeaderMap::new();
        h.insert("cookie", "a=1".parse().unwrap());
        h.insert("user-agent", "curl".parse().unwrap());
        h.insert("server", "nginx".parse().unwrap());
        rw.rewrite_headers(false, "https://e.test/x", &mut h);
        assert_eq!(h["x-a"], "hello world");
        assert!(h.get("cookie").is_none());
        assert_eq!(h["user-agent"], "sluice");
        assert!(h.get("x-absent").is_none());
        assert_eq!(h["server"], "nginx");
        rw.rewrite_headers(true, "https://e.test/x", &mut h);
        assert!(h.get("server").is_none());
        let mut h2 = HeaderMap::new();
        rw.rewrite_headers(false, "https://other.test/", &mut h2);
        assert!(h2.is_empty());
        assert!(HeaderRewrite::parse("^a header-move X").is_err());
        assert!(HeaderRewrite::parse("^a header-add").is_err());
    }

    #[tokio::test]
    async fn body_rewrites() {
        let line = r#"http-response ^https://e\.test/ "Example (\w+)" "Sluice $1" foo bar"#;
        let rw = Rewrites { body: vec![BodyRewrite::parse(line).unwrap()], ..Default::default() };
        let scripts = crate::script::ScriptHost::new(&crate::config::Config::default());
        assert!(rw.has_body(true, "https://e.test/"));
        assert!(!rw.has_body(false, "https://e.test/"));
        let body = |bytes: &[u8]| rw.rewrite_body(&scripts, true, "https://e.test/", bytes.to_vec());
        assert_eq!(body(b"<h1>Example Domain foo</h1>").await, b"<h1>Sluice Domain bar</h1>");
        assert_eq!(body(b"\xff\x00foo").await, b"\xff\x00foo", "an image is not text with mistakes in it");
        assert!(BodyRewrite::parse("http-response ^a only").is_err());
    }

    #[test]
    fn surge_lines() {
        for line in ["^http://www\\.google\\.cn http://www.google.com", "^http://a\\.test/(.*) $1"] {
            assert_eq!(UrlRewrite::parse(line).unwrap().action, UrlAction::Header, "{line}");
        }
        assert!(UrlRewrite::parse("^http://a reject").is_err() && UrlRewrite::parse("^http://a").is_err());

        let mut headers = HeaderMap::new();
        for value in ["Version/10.1 Safari/603 Safari/604", "Safari/1"] {
            headers.append("user-agent", value.parse().unwrap());
        }
        HeaderRewrite::parse("http-request ^http://e header-replace-regex User-Agent Safari/(\\d) Chrome/$1").unwrap().op.apply(&mut headers);
        HeaderRewrite::parse("^http://e header-replace-regex X-Absent a b").unwrap().op.apply(&mut headers);
        assert_eq!(headers.get_all("user-agent").iter().collect::<Vec<_>>(), ["Version/10.1 Chrome/603 Chrome/604", "Chrome/1"]);
        assert_eq!(headers.len(), 2);
        for line in ["^a header-replace-regex Date", "^a header-replace-regex Date ( b"] {
            assert!(HeaderRewrite::parse(line).is_err(), "{line}");
        }

        let jq = |line: &str| match BodyRewrite::parse(line).unwrap() {
            BodyRewrite { op: BodyOp::Jq(filter), response, .. } => (response, filter),
            other => panic!("{other:?}"),
        };
        let manual = r#"http-response-jq ^http://httpbingo.org/anything '.headers |= with_entries(select(.key | test("^X-") | not))'"#;
        assert_eq!(jq(manual), (true, r#".headers |= with_entries(select(.key | test("^X-") | not))"#.into()));
        assert_eq!(jq(r#"http-request-jq ^a ".a = \"b\"""#), (false, r#".a = "b""#.into()));
        assert_eq!(jq(r#"enabled=false http-response-jq ^a del(.ads) | .n = 1"#).1, "del(.ads) | .n = 1");
        for line in ["http-response-jq ^a", "http-response-jq ^a '.a |'", "http-response-jq ( '.a'"] {
            assert!(BodyRewrite::parse(line).is_err(), "{line}");
        }
    }

    #[test]
    fn a_switched_off_entry_is_read_and_older_lines_keep_their_meaning() {
        for line in ["enabled=false ^a b 302", "enabled=false  ^a _ reject"] {
            let r = UrlRewrite::parse(line).unwrap();
            assert_eq!((r.entry.enabled, r.entry.line.as_str(), r.re.as_str()), (false, line, "^a"));
        }
        assert!(UrlRewrite::parse("enabled=true ^a b 302").unwrap().entry.enabled);
        assert!(!HeaderRewrite::parse("enabled=false http-response ^a header-del Server").unwrap().entry.enabled);
        assert!(!BodyRewrite::parse("enabled=false http-request ^a b c").unwrap().entry.enabled);
        // The words belong to the value here, as they always did.
        let header = HeaderRewrite::parse("^a header-add Cookie a=1; enabled=false").unwrap();
        assert!(header.entry.enabled);
        assert!(matches!(&header.op, HeaderOp::Add(name, value) if name == "Cookie" && value == "a=1; enabled=false"));
        // A switched-off entry is still checked.
        assert!(UrlRewrite::parse("enabled=false ^a b 301").is_err());
    }
}
