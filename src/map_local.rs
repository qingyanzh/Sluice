//! Bounded local HTTP responses loaded when a profile is built.
//!
//! Two spellings are read. Sluice's own separates its options with commas and answers with `text`
//! unless told otherwise; Surge's separates them with spaces, answers with a `file` and names a
//! content type of its own (<https://manual.nssurge.com/http/map-local.html>):
//!
//! ```text
//! ^https://a\.test/x data-type=text, data="hello, world", status-code=201
//! ^https://a\.test/y data-type=text data="{}" header="a:b|foo:bar"
//! ```
use crate::rewrite::{Entry, Rejection};
use anyhow::{anyhow, bail, Context, Result};
use bytes::Bytes;
use http::{header, HeaderMap, HeaderName, HeaderValue, StatusCode};
use regex::Regex;
use std::borrow::Cow;
use std::path::{Path, PathBuf};
use std::time::Duration;

const MAX_BODY: u64 = 8 * 1024 * 1024;
const DAY: Duration = Duration::from_secs(86400);
const OPTIONS: [&str; 6] = ["data-type", "data", "status-code", "header", "enabled", "update-interval"];

/// The options of one line, each as written, and which spelling they are in.
pub(crate) struct Options<'a> {
    pattern: &'a str,
    spaced: bool,
    parts: Vec<&'a str>,
}

/// The option a part names, and its text after the `=`.
fn named(part: &str) -> Option<(&str, &str)> {
    part.split_once('=').map(|(key, value)| (key.trim(), value.trim()))
}

/// Whether one of the known options starts here.
fn opens(text: &str) -> bool {
    let key = text.split(|c: char| c == '=' || c.is_whitespace()).next().unwrap_or_default();
    OPTIONS.contains(&key) && text[key.len()..].trim_start().starts_with('=')
}

/// How many options outside quotes follow a character that `separates`.
fn openings(rest: &str, separates: impl Fn(char) -> bool) -> usize {
    let mut quoted = false;
    let mut found = 0;
    for (at, c) in rest.char_indices() {
        quoted ^= c == '"';
        if !quoted && separates(c) && opens(rest[at + c.len_utf8()..].trim_start()) {
            found += 1;
        }
    }
    found
}

impl<'a> Options<'a> {
    pub fn read(line: &'a str) -> Result<Self> {
        let (pattern, rest) = line.split_once(char::is_whitespace).ok_or_else(|| anyhow!("Map Local needs URL regex and options"))?;
        let rest = rest.trim();
        // A line is Surge's when nothing but spaces stands between its options. One option alone
        // could be either and keeps the meaning it always had here.
        let spaced = openings(rest, |c| c == ',') == 0 && openings(rest, char::is_whitespace) > 0;
        let parts = if spaced { Self::between_spaces(rest)? } else { Self::between_commas(rest)? };
        Ok(Options { pattern, spaced, parts })
    }

    fn between_commas(rest: &str) -> Result<Vec<&str>> {
        let mut quoted = false;
        let mut parts = Vec::new();
        let mut start = 0;
        for (index, c) in rest.char_indices() {
            quoted ^= c == '"';
            if c == ',' && !quoted {
                parts.push(rest[start..index].trim());
                start = index + 1;
            }
        }
        if quoted {
            bail!("unterminated Map Local quote");
        }
        parts.push(rest[start..].trim());
        Ok(parts)
    }

    /// A quoted value ends at the quote that another option or the end of the line follows: JSON is
    /// often written into `data` with its own quotes as they are.
    fn between_spaces(mut rest: &str) -> Result<Vec<&str>> {
        let mut parts = Vec::new();
        while !rest.is_empty() {
            let equals = rest.find('=').ok_or_else(|| anyhow!("Map Local options require key=value"))?;
            let value = rest.len() - rest[equals + 1..].trim_start().len();
            let end = if rest[value..].starts_with('"') {
                rest[value + 1..]
                    .match_indices('"')
                    .map(|(at, _)| value + 1 + at + 1)
                    .find(|&end| rest[end..].trim().is_empty() || (rest[end..].starts_with(char::is_whitespace) && opens(rest[end..].trim_start())))
                    .ok_or_else(|| anyhow!("unterminated Map Local quote"))?
            } else {
                rest[value..].find(char::is_whitespace).map_or(rest.len(), |at| value + at)
            };
            parts.push(&rest[..end]);
            rest = rest[end..].trim_start();
        }
        Ok(parts)
    }

    fn value(&self, raw: &'a str) -> Cow<'a, str> {
        if !self.spaced {
            return raw.trim_matches('"').into();
        }
        let Some(inner) = raw.strip_prefix('"').and_then(|v| v.strip_suffix('"')) else { return raw.into() };
        // Escaped throughout, or not at all: a `\"` among bare quotes is the JSON's own.
        let bare = inner.match_indices('"').any(|(at, _)| !inner[..at].ends_with('\\'));
        if bare {
            inner.into()
        } else {
            inner.replace("\\\"", "\"").into()
        }
    }

    fn all(&self) -> impl Iterator<Item = Result<(&'a str, Cow<'a, str>)>> + '_ {
        self.parts.iter().map(|part| named(part).map(|(key, raw)| (key, self.value(raw))).ok_or_else(|| anyhow!("Map Local options require key=value")))
    }

    pub fn kind(&self) -> Cow<'a, str> {
        let written = self.parts.iter().filter_map(|part| named(part)).find(|(key, _)| key.eq_ignore_ascii_case("data-type"));
        written.map_or(if self.spaced { "file" } else { "text" }.into(), |(_, raw)| self.value(raw))
    }

    /// The line with another `data`, everything else as it was.
    pub fn with_data(&self, change: impl Fn(&str) -> Result<String>) -> Result<String> {
        let mut parts = Vec::new();
        for part in &self.parts {
            parts.push(match named(part) {
                Some((key, raw)) if key.eq_ignore_ascii_case("data") => format!("{key}=\"{}\"", change(&self.value(raw))?),
                _ => part.to_string(),
            });
        }
        Ok(format!("{} {}", self.pattern, parts.join(if self.spaced { " " } else { "," })))
    }
}

#[derive(Debug, Clone)]
pub struct MapLocal {
    pub entry: Entry,
    pattern: Regex,
    pub file: Option<PathBuf>,
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Bytes,
    /// How long a downloaded file is good for, when the entry says so; `Duration::MAX` for ever.
    pub refresh: Option<Duration>,
}

impl MapLocal {
    pub fn parse(line: &str) -> Result<Self> {
        let options = Options::read(line)?;
        let mut map = Self {
            entry: Entry { line: line.to_string(), enabled: true },
            pattern: Regex::new(options.pattern)?,
            file: None,
            status: StatusCode::OK,
            headers: HeaderMap::new(),
            body: Bytes::new(),
            refresh: None,
        };
        let mut data = None;
        let mut seen = std::collections::HashSet::new();
        for option in options.all() {
            let (key, value) = option?;
            if !seen.insert(key) {
                bail!("duplicate Map Local option {key}");
            }
            match key {
                "data-type" => {}
                "data" => data = Some(value),
                "enabled" => {
                    map.entry.enabled = match &*value {
                        "true" => true,
                        "false" => false,
                        _ => bail!("Map Local enabled must be true or false"),
                    }
                }
                "status-code" => map.status = value.parse()?,
                "header" => map.headers = headers(&value)?,
                "update-interval" => {
                    let seconds: i64 = value.parse().context("Map Local update-interval")?;
                    map.refresh = Some(u64::try_from(seconds).map_or(Duration::MAX, |s| Duration::from_secs(s.max(60))));
                }
                _ => bail!("unsupported Map Local option {key:?}"),
            }
        }
        let kind = options.kind();
        let data = match data {
            Some(data) => data,
            None if kind == "tiny-gif" => "".into(),
            None => bail!("Map Local needs data"),
        };
        match &*kind {
            "text" => map.body = data.into_owned().into(),
            "file" => map.file = Some(data.into_owned().into()),
            "tiny-gif" => map.body = Rejection::GIF.into(),
            "base64" => {
                use base64::Engine;
                map.body = base64::engine::general_purpose::STANDARD.decode(&*data)?.into();
            }
            _ => bail!("unsupported Map Local data-type {kind:?} (file, text, tiny-gif, base64)"),
        }
        if map.body.len() as u64 > MAX_BODY {
            bail!("Map Local body exceeds 8 MiB");
        }
        if map.status.is_informational() {
            bail!("Map Local requires a final HTTP status");
        }
        // A comma line never named a type by itself, and what it answers stays as it was.
        if !map.headers.contains_key(header::CONTENT_TYPE) && (options.spaced || kind == "tiny-gif") {
            let of = match &*kind {
                "text" => "text/plain",
                "tiny-gif" => "image/gif",
                _ => map.file.as_deref().map_or("application/octet-stream", media_type),
            };
            map.headers.insert(header::CONTENT_TYPE, HeaderValue::from_static(of));
        }
        Ok(map)
    }

    pub async fn load(&mut self, base: &Path) -> Result<()> {
        if let Some(path) = &self.file {
            let source = path.to_string_lossy();
            if self.is_remote() || source.starts_with("file://") {
                self.body = crate::ruleset::fetch_bytes(&source, base, self.refresh.unwrap_or(DAY), MAX_BODY as usize).await?.into();
                return Ok(());
            }
            let path = base.join(path);
            use tokio::io::AsyncReadExt;
            let file = tokio::fs::File::open(&path).await.with_context(|| format!("Map Local file {}", path.display()))?;
            let mut body = Vec::new();
            file.take(MAX_BODY + 1).read_to_end(&mut body).await?;
            if body.len() as u64 > MAX_BODY {
                bail!("Map Local file exceeds 8 MiB");
            }
            self.body = body.into();
        }
        Ok(())
    }

    /// Its file is downloaded, not read from this Mac.
    pub fn is_remote(&self) -> bool {
        self.file.as_ref().is_some_and(|file| ["http://", "https://"].iter().any(|scheme| file.to_string_lossy().starts_with(scheme)))
    }

    pub fn matches(&self, url: &str) -> bool {
        self.pattern.is_match(url)
    }
}

/// `name:value` pairs between `|`, or, with no colon in it, base64 of one header a line.
fn headers(text: &str) -> Result<HeaderMap> {
    use base64::Engine;
    let needs = || anyhow!("Map Local header requires name:value");
    let decoded;
    let lines: Vec<&str> = if text.contains(':') {
        text.split('|').collect()
    } else {
        decoded = String::from_utf8(base64::engine::general_purpose::STANDARD.decode(text).map_err(|_| needs())?)?;
        decoded.lines().filter(|line| !line.trim().is_empty()).collect()
    };
    let mut map = HeaderMap::new();
    for line in lines {
        let (name, value) = line.split_once(':').ok_or_else(needs)?;
        let name: HeaderName = name.trim().parse()?;
        if matches!(name.as_str(), "transfer-encoding" | "content-length" | "connection") {
            bail!("Map Local cannot override framing headers");
        }
        map.append(name, HeaderValue::from_str(value.trim())?);
    }
    Ok(map)
}

/// The type a file's name stands for, of those a mapped response usually has.
fn media_type(file: &Path) -> &'static str {
    let text = file.to_string_lossy();
    let name = text.split(['?', '#']).next().unwrap_or_default().rsplit('/').next().unwrap_or_default();
    match name.rsplit_once('.').map(|(_, ending)| ending.to_ascii_lowercase()).as_deref() {
        Some("json") => "application/json",
        Some("js" | "mjs") => "text/javascript",
        Some("css") => "text/css",
        Some("html" | "htm") => "text/html",
        Some("txt" | "conf" | "list") => "text/plain",
        Some("xml" | "plist") => "application/xml",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("gif") => "image/gif",
        Some("webp") => "image/webp",
        Some("svg") => "image/svg+xml",
        Some("ico") => "image/x-icon",
        Some("mp4") => "video/mp4",
        Some("m3u8") => "application/vnd.apple.mpegurl",
        Some("mp3") => "audio/mpeg",
        Some("pdf") => "application/pdf",
        _ => "application/octet-stream",
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(line: &str) -> String {
        let map = MapLocal::parse(line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
        let mut headers: Vec<_> = map.headers.iter().map(|(k, v)| format!("{k}={}", v.to_str().unwrap())).collect();
        headers.sort();
        format!("{} {} {:?} {}", map.status.as_u16(), headers.join("|"), map.file.unwrap_or_default(), String::from_utf8_lossy(&map.body))
    }

    /// The manual's own lines, and the ways modules write JSON.
    #[test]
    fn surge_lines() {
        for (line, expected) in [
            (r#"^http://surgetest\.com/json data-type=text data="{}" status-code=500"#, r#"500 content-type=text/plain "" {}"#),
            (
                r#"^http://surgetest\.com/file data-type=file data="data/map-local.json" header="a:b|foo:bar""#,
                r#"200 a=b|content-type=application/json|foo=bar "data/map-local.json" "#,
            ),
            (r#"^http://surgetest\.com/base64 data="dGVzdA==" data-type=base64"#, r#"200 content-type=application/octet-stream "" test"#),
            (r#"^x data="map.bin" header="Content-Type:text/css""#, r#"200 content-type=text/css "map.bin" "#),
            (r#"^x data-type=text data="{"code": 0, "data": []}" status-code=200"#, r#"200 content-type=text/plain "" {"code": 0, "data": []}"#),
            (r#"^x data-type=text data="{\"a\": \"b, c\"}""#, r#"200 content-type=text/plain "" {"a": "b, c"}"#),
            (r#"^x data-type=text data="" status-code=204"#, r#"204 content-type=text/plain "" "#),
            (r#"^x data-type=text data="a" header="YTpiCmZvbzpiYXI=""#, r#"200 a=b|content-type=text/plain|foo=bar "" a"#),
        ] {
            assert_eq!(read(line), expected, "{line}");
        }
        for line in ["^x data-type=tiny-gif", "^x data-type=tiny-gif status-code=200", r#"^x data-type=tiny-gif, data="ignored""#] {
            let map = MapLocal::parse(line).unwrap();
            assert_eq!((&map.body[..], &map.headers["content-type"]), (Rejection::GIF, &HeaderValue::from_static("image/gif")), "{line}");
        }
        let refresh = |line: &str| MapLocal::parse(line).unwrap().refresh;
        assert_eq!(refresh(r#"^x data-type=file data="https://e.test/a" update-interval=3600"#), Some(Duration::from_secs(3600)));
        assert_eq!(refresh(r#"^x data-type=file data="https://e.test/a" update-interval=-1"#), Some(Duration::MAX));
        assert!(!MapLocal::parse(r#"^x data-type=text data="a" enabled=false"#).unwrap().entry.enabled);
        for line in [
            r#"^x data-type=text data="a" other=1"#,
            r#"^x data-type=text data="a"#,
            "^x data-type=text data=a b",
            "^x data-type=video data=a",
            "^x data-type=text status-code=200",
        ] {
            assert!(MapLocal::parse(line).is_err(), "{line}");
        }
    }

    #[test]
    fn comma_lines_keep_their_meaning() {
        for (line, expected) in [
            ("^x data=hello world, status-code=201", r#"201  "" hello world"#),
            (r#"^x data-type=text, data="a status-code=9", header="A:b, c""#, r#"200 a=b, c "" a status-code=9"#),
            ("^x data=only one", r#"200  "" only one"#),
            (r#"^x data="map.json""#, r#"200  "" map.json"#),
            ("^x data = a , data-type = text", r#"200  "" a"#),
            ("^x data-type=file,data=a.json", r#"200  "a.json" "#),
        ] {
            assert_eq!(read(line), expected, "{line}");
        }
    }

    #[tokio::test]
    async fn remote_files_keep_binary_bytes_and_reject_oversized_replacements() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let origin = format!("http://{}", listener.local_addr().unwrap());
        let source = format!("{origin}/binary");
        let uncached = format!("{origin}/oversized");
        let bytes = vec![0, 0xff, 0x80, 1, 2];
        let server_bytes = bytes.clone();
        let server = tokio::spawn(async move {
            for index in 0..3 {
                let (mut stream, _) = listener.accept().await.unwrap();
                let mut head = Vec::new();
                while !head.ends_with(b"\r\n\r\n") {
                    head.push(stream.read_u8().await.unwrap());
                }
                let body = if index == 0 { server_bytes.clone() } else { vec![b'x'; MAX_BODY as usize + 1] };
                stream.write_all(format!("HTTP/1.1 200 OK\r\nContent-Length: {}\r\n\r\n", body.len()).as_bytes()).await.unwrap();
                stream.write_all(&body).await.unwrap();
            }
        });
        let mut map = MapLocal::parse(&format!(".* data-type=file,data={source}")).unwrap();
        map.load(Path::new(".")).await.unwrap();
        assert_eq!(map.body, bytes);
        let cache = crate::ruleset::cache_path(&source, None).with_extension("dat");
        std::fs::File::open(&cache).unwrap().set_modified(std::time::SystemTime::UNIX_EPOCH).unwrap();
        map.load(Path::new(".")).await.unwrap();
        assert_eq!(map.body, bytes, "An oversized refresh must use the last valid body");
        assert_eq!(std::fs::read(&cache).unwrap(), bytes);
        let mut oversized = MapLocal::parse(&format!(".* data-type=file,data={uncached}")).unwrap();
        let error = oversized.load(Path::new(".")).await.unwrap_err();
        assert!(format!("{error:#}").contains("resource exceeds"), "{error:#}");
        assert!(oversized.body.is_empty());
        server.await.unwrap();
        std::fs::remove_file(cache).unwrap();
    }

    #[tokio::test]
    async fn quoted_text_headers_and_relative_files() {
        let map =
            MapLocal::parse(r#"^https://example\.com/test data-type=text, data="hello, world", status-code=201, header="Content-Type:text/plain|X-Test:yes""#)
                .unwrap();
        assert!(map.matches("https://example.com/test"));
        assert!(!map.matches("https://elsewhere.com/test"));
        assert_eq!(map.body, &b"hello, world"[..]);
        assert_eq!(map.status, 201);
        assert_eq!(map.headers["x-test"], "yes");
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-map-{}", rand::random::<u64>())));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("response.txt"), b"from file").unwrap();
        let mut map = MapLocal::parse(".* data-type=file,data=response.txt").unwrap();
        map.load(&dir).await.unwrap();
        assert_eq!(map.body, &b"from file"[..]);
        std::fs::remove_dir_all(dir).unwrap();
        assert!(MapLocal::parse(".* data=hi,header=Content-Length:2").is_err());
        assert!(MapLocal::parse(".* data=hi,status-code=100").is_err());
        assert!(MapLocal::parse(".* data=hi,unknown=true").is_err());
        assert!(!MapLocal::parse(".* data-type=file, data=gone.txt, enabled=false").unwrap().entry.enabled);
        assert!(MapLocal::parse(".* data=hi,enabled=no").is_err());
    }
}
