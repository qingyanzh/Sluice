//! `[URL Rewrite]`, `[Header Rewrite]` and `[Body Rewrite]`: INI-style HTTP rewriting,
//! applied to plain HTTP and to HTTPS that [`mitm`](crate::mitm) decrypts.
//!
//! ```text
//! [URL Rewrite]
//! ^https?://old\.example\.com/(.*) https://new.example.com/$1 302    # 302 | 307 | reject | header
//! [Header Rewrite]
//! http-request ^https://example\.com/ header-add X-Sluice yes        # header-add | header-del | header-replace
//! http-response ^https://example\.com/ header-del Server
//! [Body Rewrite]
//! http-response ^https://example\.com/ "Example Domain" "Sluice Domain"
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

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum HeaderOp {
    Add(String, String),
    Del(String),
    Replace(String, String),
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
    pub pairs: Vec<(Regex, String)>,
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
        let [re, replacement, kind] = t.as_slice() else { bail!("expected `regex replacement 302|307|reject|header`") };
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
            bail!("expected `[http-request|http-response] regex header-add|header-del|header-replace name [value]`");
        }
        let (re, op, name) = (regex(&t[0])?, t[1].to_ascii_lowercase(), t[2].clone());
        HeaderName::from_bytes(name.as_bytes()).map_err(|_| anyhow!("bad header name {name:?}"))?;
        let value = t[3..].join(" ");
        let op = match op.as_str() {
            "header-add" => HeaderOp::Add(name, value),
            "header-del" => HeaderOp::Del(name),
            "header-replace" => HeaderOp::Replace(name, value),
            o => bail!("unknown header operation {o:?}"),
        };
        if let HeaderOp::Add(_, v) | HeaderOp::Replace(_, v) = &op {
            HeaderValue::from_str(v).map_err(|_| anyhow!("bad header value {v:?}"))?;
        }
        Ok(HeaderRewrite { entry, response, re, op })
    }
}

impl BodyRewrite {
    pub fn parse(line: &str) -> Result<Self> {
        let (entry, text) = Entry::split(line);
        let mut t = tokens(text)?;
        let response = direction(&mut t);
        if t.len() < 3 || t.len() % 2 == 0 {
            bail!("expected `http-request|http-response url-regex pattern replacement [pattern replacement...]`");
        }
        let pairs = t[1..].chunks(2).map(|p| Ok((regex(&p[0])?, p[1].clone()))).collect::<Result<_>>()?;
        Ok(BodyRewrite { entry, response, re: regex(&t[0])?, pairs })
    }
}

impl BodyRewrite {
    pub fn apply(&self, text: String) -> String {
        self.pairs.iter().fold(text, |text, (re, to)| re.replace_all(&text, to.as_str()).into_owned())
    }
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

    pub fn rewrite_body(&self, response: bool, url: &str, body: &[u8]) -> Vec<u8> {
        let text = String::from_utf8_lossy(body).into_owned();
        self.body_matches(response, url).fold(text, |text, r| r.apply(text)).into_bytes()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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

    #[test]
    fn body_rewrites() {
        let rw = Rewrites {
            body: vec![BodyRewrite::parse(r#"http-response ^https://e\.test/ "Example (\w+)" "Sluice $1" foo bar"#).unwrap()],
            ..Default::default()
        };
        assert!(rw.has_body(true, "https://e.test/"));
        assert!(!rw.has_body(false, "https://e.test/"));
        assert_eq!(rw.rewrite_body(true, "https://e.test/", b"<h1>Example Domain foo</h1>"), b"<h1>Sluice Domain bar</h1>");
        assert!(BodyRewrite::parse("http-response ^a only").is_err());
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
        assert_eq!(header.op, HeaderOp::Add("Cookie".into(), "a=1; enabled=false".into()));
        // A switched-off entry is still checked.
        assert!(UrlRewrite::parse("enabled=false ^a b 301").is_err());
    }
}
