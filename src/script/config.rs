use anyhow::{anyhow, bail, ensure, Result};
use serde::Serialize;
use std::time::Duration;

#[derive(Clone, Debug, Serialize)]
pub struct ScriptConfig {
    pub name: String,
    #[serde(rename = "type")]
    pub kind: String,
    pub path: String,
    pub enabled: bool,
    pub pattern: Option<String>,
    pub cronexp: Option<String>,
    pub event_name: Option<String>,
    pub requires_body: bool,
    pub max_size: usize,
    pub binary_body_mode: bool,
    pub full_header_mode: bool,
    pub timeout: f64,
    pub argument: String,
    pub debug: bool,
    pub update_interval: u64,
    #[serde(skip)]
    pub source: Option<std::sync::Arc<str>>,
    pub hash: Option<String>,
    pub error: Option<String>,
    #[serde(skip)]
    pub regex: Option<regex::Regex>,
}

impl ScriptConfig {
    pub fn parse(line: &str) -> Result<Self> {
        let (name, params) = line.split_once('=').ok_or_else(|| anyhow!("script needs name = options"))?;
        ensure!(!name.trim().is_empty(), "script needs a name");
        let mut s = Self {
            name: name.trim().into(),
            kind: String::new(),
            path: String::new(),
            enabled: true,
            pattern: None,
            cronexp: None,
            event_name: None,
            requires_body: false,
            max_size: 1024 * 1024,
            binary_body_mode: false,
            full_header_mode: false,
            timeout: 5.0,
            argument: String::new(),
            debug: false,
            update_interval: 86400,
            source: None,
            hash: None,
            error: None,
            regex: None,
        };
        let boolean = |v: &str| -> Result<bool> {
            match v {
                "true" => Ok(true),
                "false" => Ok(false),
                _ => bail!("script boolean must be true or false"),
            }
        };
        let mut seen = std::collections::HashSet::new();
        for part in crate::module::split_params(params) {
            let (key, value) = part.split_once('=').ok_or_else(|| anyhow!("script option needs key=value"))?;
            let key = key.trim();
            ensure!(seen.insert(key.to_string()), "duplicate script option {key}");
            let value = value.trim();
            ensure!(!value.starts_with('"') || value.ends_with('"') && value.len() >= 2, "unclosed script option quote");
            let value = value.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(value);
            match key {
                "type" => s.kind = value.into(),
                "script-path" => s.path = value.into(),
                "enabled" => s.enabled = boolean(value)?,
                "pattern" => s.pattern = Some(value.into()),
                "cronexp" => s.cronexp = Some(value.into()),
                "event-name" => s.event_name = Some(value.into()),
                "requires-body" => s.requires_body = boolean(value)?,
                "max-size" => s.max_size = value.parse()?,
                "binary-body-mode" => s.binary_body_mode = boolean(value)?,
                "full-header-mode" => s.full_header_mode = boolean(value)?,
                "timeout" => s.timeout = value.parse()?,
                "argument" => s.argument = value.into(),
                "debug" => s.debug = boolean(value)?,
                "script-update-interval" => s.update_interval = value.parse()?,
                "engine" => ensure!(matches!(value, "auto" | "jsc"), "unsupported script engine {value}"),
                "wake-system" => {
                    boolean(value)?;
                }
                _ => bail!("unknown script option {key:?}"),
            }
        }
        ensure!(matches!(s.kind.as_str(), "http-request" | "http-response" | "rule" | "dns" | "event" | "cron"), "unsupported script type {:?}", s.kind);
        ensure!(!s.path.is_empty(), "script-path is required");
        ensure!(s.timeout.is_finite() && s.timeout > 0.0 && s.timeout <= 300.0, "script timeout must be in (0, 300]");
        ensure!((1..=16 * 1024 * 1024).contains(&s.max_size), "script max-size must be 1..16777216");
        if s.kind.starts_with("http-") {
            s.regex = Some(regex::Regex::new(s.pattern.as_deref().ok_or_else(|| anyhow!("HTTP script needs pattern"))?)?);
        }
        if s.kind == "cron" {
            super::parse_cron(s.cronexp.as_deref().ok_or_else(|| anyhow!("cron script needs cronexp"))?)?;
        }
        if s.kind == "event" {
            ensure!(
                matches!(s.event_name.as_deref(), Some("network-changed" | "engine-started" | "profile-reloaded" | "notification")),
                "unsupported or missing event-name"
            );
        }
        Ok(s)
    }
    pub fn limit(&self) -> Duration {
        Duration::from_secs_f64(self.timeout)
    }
}
