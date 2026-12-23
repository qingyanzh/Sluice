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

/// What is wrong with one option, so an editor can say it beside its field.
#[derive(Debug)]
pub struct OptionError {
    pub option: String,
    pub reason: String,
}
impl std::fmt::Display for OptionError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(&self.reason)
    }
}
impl std::error::Error for OptionError {}
fn wrong(option: &str, error: impl Into<anyhow::Error>) -> anyhow::Error {
    OptionError { option: option.into(), reason: format!("{:#}", error.into()) }.into()
}

impl ScriptConfig {
    pub fn parse(line: &str) -> Result<Self> {
        let (name, params) = line.split_once('=').ok_or_else(|| wrong("name", anyhow!("script needs name = options")))?;
        if name.trim().is_empty() {
            return Err(wrong("name", anyhow!("script needs a name")));
        }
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
        let mut seen = std::collections::HashSet::new();
        for part in crate::module::split_params(params) {
            let (key, value) = part.split_once('=').ok_or_else(|| anyhow!("script option needs key=value"))?;
            let key = key.trim();
            if !seen.insert(key.to_string()) {
                return Err(wrong(key, anyhow!("duplicate script option {key}")));
            }
            s.set(key, value.trim()).map_err(|e| wrong(key, e))?;
        }
        s.validate()?;
        Ok(s)
    }

    fn set(&mut self, key: &str, value: &str) -> Result<()> {
        let boolean = |v: &str| -> Result<bool> {
            match v {
                "true" => Ok(true),
                "false" => Ok(false),
                _ => bail!("script boolean must be true or false"),
            }
        };
        ensure!(!value.starts_with('"') || value.ends_with('"') && value.len() >= 2, "unclosed script option quote");
        let value = value.strip_prefix('"').and_then(|v| v.strip_suffix('"')).unwrap_or(value);
        match key {
            "type" => self.kind = value.into(),
            "script-path" => self.path = value.into(),
            "enabled" => self.enabled = boolean(value)?,
            "pattern" => self.pattern = Some(value.into()),
            "cronexp" => self.cronexp = Some(value.into()),
            "event-name" => self.event_name = Some(value.into()),
            "requires-body" => self.requires_body = boolean(value)?,
            "max-size" => self.max_size = value.parse()?,
            "binary-body-mode" => self.binary_body_mode = boolean(value)?,
            "full-header-mode" => self.full_header_mode = boolean(value)?,
            "timeout" => self.timeout = value.parse()?,
            "argument" => self.argument = value.into(),
            "debug" => self.debug = boolean(value)?,
            "script-update-interval" => self.update_interval = value.parse()?,
            "engine" => ensure!(matches!(value, "auto" | "jsc"), "unsupported script engine {value}"),
            "wake-system" => {
                boolean(value)?;
            }
            _ => bail!("unknown script option {key:?}"),
        }
        Ok(())
    }

    /// What the options must be together, once all are read.
    fn validate(&mut self) -> Result<()> {
        let check = |option: &str, ok: bool, reason: String| if ok { Ok(()) } else { Err(wrong(option, anyhow!(reason))) };
        check(
            "type",
            matches!(self.kind.as_str(), "http-request" | "http-response" | "rule" | "dns" | "event" | "cron"),
            format!("unsupported script type {:?}", self.kind),
        )?;
        check("script-path", !self.path.is_empty(), "script-path is required".into())?;
        check("timeout", self.timeout.is_finite() && self.timeout > 0.0 && self.timeout <= 300.0, "script timeout must be in (0, 300]".into())?;
        check("max-size", (1..=16 * 1024 * 1024).contains(&self.max_size), "script max-size must be 1..16777216".into())?;
        if self.kind.starts_with("http-") {
            let pattern = self.pattern.as_deref().ok_or_else(|| wrong("pattern", anyhow!("HTTP script needs pattern")))?;
            self.regex = Some(regex::Regex::new(pattern).map_err(|e| wrong("pattern", e))?);
        }
        if self.kind == "cron" {
            let expression = self.cronexp.as_deref().ok_or_else(|| wrong("cronexp", anyhow!("cron script needs cronexp")))?;
            super::parse_cron(expression).map_err(|e| wrong("cronexp", e))?;
        }
        if self.kind == "event" {
            let known = matches!(self.event_name.as_deref(), Some("network-changed" | "engine-started" | "profile-reloaded" | "notification"));
            check("event-name", known, "unsupported or missing event-name".into())?;
        }
        Ok(())
    }
    pub fn limit(&self) -> Duration {
        Duration::from_secs_f64(self.timeout)
    }
}
