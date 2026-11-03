//! Bounded local HTTP responses loaded when a profile is built.
use anyhow::{anyhow, bail, Context, Result};
use http::{HeaderMap, HeaderName, HeaderValue, StatusCode};
use regex::Regex;
use std::path::{Path, PathBuf};

const MAX_BODY: u64 = 8 * 1024 * 1024;

#[derive(Debug, Clone)]
pub struct MapLocal {
    pattern: Regex,
    file: Option<PathBuf>,
    pub status: StatusCode,
    pub headers: HeaderMap,
    pub body: Vec<u8>,
}

impl MapLocal {
    pub fn parse(line: &str) -> Result<Self> {
        let (pattern, rest) = line
            .split_once(char::is_whitespace)
            .ok_or_else(|| anyhow!("Map Local needs URL regex and options"))?;
        let mut map = Self {
            pattern: Regex::new(pattern)?,
            file: None,
            status: StatusCode::OK,
            headers: HeaderMap::new(),
            body: Vec::new(),
        };
        // Options are comma separated; quotes preserve commas in text and file paths.
        let mut quoted = false;
        let mut parts = Vec::new();
        let mut start = 0;
        for (index, c) in rest.char_indices() {
            if c == '"' {
                quoted = !quoted;
            }
            if c == ',' && !quoted {
                parts.push(&rest[start..index]);
                start = index + 1;
            }
        }
        if quoted {
            bail!("unterminated Map Local quote");
        }
        parts.push(&rest[start..]);
        let mut kind = "text";
        let mut data = None;
        let mut seen = std::collections::HashSet::new();
        for part in parts {
            let (key, value) = part
                .trim()
                .split_once('=')
                .ok_or_else(|| anyhow!("Map Local options require key=value"))?;
            let key = key.trim();
            let value = value.trim().trim_matches('"');
            if !seen.insert(key) {
                bail!("duplicate Map Local option {key}");
            }
            match key {
                "data-type" => kind = value,
                "data" => data = Some(value),
                "status-code" => map.status = value.parse()?,
                "header" => {
                    for header in value.split('|') {
                        let (name, value) = header
                            .split_once(':')
                            .ok_or_else(|| anyhow!("Map Local header requires name:value"))?;
                        let name: HeaderName = name.trim().parse()?;
                        if matches!(
                            name.as_str(),
                            "transfer-encoding" | "content-length" | "connection"
                        ) {
                            bail!("Map Local cannot override framing headers");
                        }
                        map.headers
                            .append(name, HeaderValue::from_str(value.trim())?);
                    }
                }
                _ => bail!("unsupported Map Local option {key:?}"),
            }
        }
        let data = data.ok_or_else(|| anyhow!("Map Local needs data"))?;
        match kind {
            "text" => {
                map.body = data.as_bytes().to_vec();
            }
            "file" => map.file = Some(data.into()),
            "base64" => {
                use base64::Engine;
                map.body = base64::engine::general_purpose::STANDARD.decode(data)?;
            }
            _ => bail!("unsupported Map Local data-type {kind:?} (text, file, base64)"),
        }
        if map.body.len() as u64 > MAX_BODY {
            bail!("Map Local body exceeds 8 MiB");
        }
        if map.status.is_informational() {
            bail!("Map Local requires a final HTTP status");
        }
        Ok(map)
    }

    pub async fn load(&mut self, base: &Path) -> Result<()> {
        if let Some(path) = &self.file {
            let path = base.join(path);
            use tokio::io::AsyncReadExt;
            let file = tokio::fs::File::open(&path)
                .await
                .with_context(|| format!("Map Local file {}", path.display()))?;
            self.body.clear();
            file.take(MAX_BODY + 1).read_to_end(&mut self.body).await?;
            if self.body.len() as u64 > MAX_BODY {
                bail!("Map Local file exceeds 8 MiB");
            }
        }
        Ok(())
    }

    pub fn matches(&self, url: &str) -> bool {
        self.pattern.is_match(url)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[tokio::test]
    async fn quoted_text_headers_and_relative_files() {
        let map = MapLocal::parse(r#"^https://example\.com/test data-type=text, data="hello, world", status-code=201, header="Content-Type:text/plain|X-Test:yes""#).unwrap();
        assert!(map.matches("https://example.com/test"));
        assert!(!map.matches("https://elsewhere.com/test"));
        assert_eq!(map.body, b"hello, world");
        assert_eq!(map.status, 201);
        assert_eq!(map.headers["x-test"], "yes");
        let dir = std::env::temp_dir().join(format!("sluice-map-{}", rand::random::<u64>()));
        std::fs::create_dir(&dir).unwrap();
        std::fs::write(dir.join("response.txt"), b"from file").unwrap();
        let mut map = MapLocal::parse(".* data-type=file,data=response.txt").unwrap();
        map.load(&dir).await.unwrap();
        assert_eq!(map.body, b"from file");
        std::fs::remove_dir_all(dir).unwrap();
        assert!(MapLocal::parse(".* data=hi,header=Content-Length:2").is_err());
        assert!(MapLocal::parse(".* data=hi,status-code=100").is_err());
        assert!(MapLocal::parse(".* data=hi,unknown=true").is_err());
    }
}
