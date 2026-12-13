//! Stable per-connection failures, independent of the current-problems notice catalog.
//! Classify typed errors at their owner; never inspect error or note wording.
use std::{error::Error, fmt, io};

use serde::{Deserialize, Serialize};

macro_rules! codes {
    ($($variant:ident = $name:literal,)*) => {
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
        pub enum Code { $(#[serde(rename = $name)] $variant,)* }
        impl Code {
            pub const ALL: &'static [Self] = &[$(Self::$variant,)*];
            pub fn name(self) -> &'static str { match self { $(Self::$variant => $name,)* } }
        }
    };
}

codes! {
    Failed = "connection.failed",
    Connect = "connection.connect",
    Handshake = "connection.handshake",
    Authentication = "connection.authentication",
    Denied = "connection.denied",
    Refused = "connection.refused",
    Unreachable = "connection.unreachable",
    Timeout = "connection.timeout",
    Dns = "connection.dns",
    Tls = "connection.tls",
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Stage {
    Node,
    #[default]
    Target,
}

impl Stage {
    pub fn name(self) -> &'static str {
        match self {
            Self::Node => "node",
            Self::Target => "target",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Failure {
    pub code: Code,
    pub stage: Stage,
}

impl Failure {
    pub fn new(code: Code, stage: Stage) -> Self {
        Self { code, stage }
    }

    /// The outer annotation owns the boundary (e.g. a relay's intermediate target is
    /// actually another node). Generic annotations preserve any existing classification.
    pub fn of(error: &anyhow::Error, stage: Stage, fallback: Code) -> Self {
        for cause in error.chain() {
            if let Some(failure) = annotated(cause) {
                return failure;
            }
        }
        let code = error.chain().find_map(typed_code).unwrap_or(fallback);
        Self { code, stage }
    }

    pub fn of_io(error: &io::Error, stage: Stage) -> Self {
        let error: &(dyn Error + 'static) = error;
        let mut next = Some(error);
        while let Some(cause) = next {
            if let Some(failure) = annotated(cause) {
                return failure;
            }
            next = cause.source();
        }
        let mut next = Some(error);
        while let Some(cause) = next {
            if let Some(code) = typed_code(cause) {
                return Self::new(code, stage);
            }
            next = cause.source();
        }
        Self::new(Code::Failed, stage)
    }

    /// Explicit facts override an earlier transport fallback, keeping the original error.
    pub fn wrap(self, error: impl Into<anyhow::Error>) -> anyhow::Error {
        let error = error.into();
        let message = error.to_string();
        anyhow::Error::new(Cause {
            failure: self,
            message,
            source: error,
        })
    }
    pub fn error(self, message: impl Into<String>) -> anyhow::Error {
        self.wrap(anyhow::anyhow!(message.into()))
    }

    /// A valid HTTP CONNECT response: only statuses with known target semantics say target.
    pub fn http_status(status: u16) -> Self {
        match status {
            401 | 407 => Self::new(Code::Authentication, Stage::Node),
            403 => Self::new(Code::Denied, Stage::Target),
            502 => Self::new(Code::Failed, Stage::Target),
            504 => Self::new(Code::Timeout, Stage::Target),
            _ => Self::new(Code::Handshake, Stage::Node),
        }
    }

    pub fn socks_status(status: u8) -> Self {
        match status {
            1 => Self::new(Code::Failed, Stage::Target),
            2 => Self::new(Code::Denied, Stage::Target),
            3 | 4 => Self::new(Code::Unreachable, Stage::Target),
            5 => Self::new(Code::Refused, Stage::Target),
            6 => Self::new(Code::Timeout, Stage::Target),
            _ => Self::new(Code::Handshake, Stage::Node),
        }
    }
}

#[derive(Debug)]
struct Cause {
    failure: Failure,
    message: String,
    source: anyhow::Error,
}
impl fmt::Display for Cause {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(&self.message)
    }
}
impl Error for Cause {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
        Some(self.source.as_ref())
    }
}

/// An error's causes as `{:#}` joins them, each said once: a link whose text is the previous
/// link's is left out. A `Cause` repeats the top message of the error it wraps (so `to_string`
/// reads as before), and `Failure::error("X")` wraps a message "X"; joined plainly they read
/// "connect to 127.0.0.1:1: connect to 127.0.0.1:1: Connection refused" (VM round 16). Every
/// link stays in the chain for whoever looks for its type; only the words are deduplicated.
pub fn chain_text(error: &anyhow::Error) -> String {
    let mut out = String::new();
    let mut last: Option<String> = None;
    for link in error.chain() {
        let text = link.to_string();
        if last.as_deref() == Some(text.as_str()) { continue; }
        if !out.is_empty() { out.push_str(": "); }
        out.push_str(&text);
        last = Some(text);
    }
    out
}

fn annotated(error: &(dyn Error + 'static)) -> Option<Failure> {
    error
        .downcast_ref::<Cause>()
        .map(|c| c.failure)
        .or_else(|| {
            error
                .downcast_ref::<io::Error>()
                .and_then(io::Error::get_ref)
                .and_then(|inner| inner.downcast_ref::<Cause>())
                .map(|c| c.failure)
        })
}

fn typed_code(error: &(dyn Error + 'static)) -> Option<Code> {
    if error.is::<tokio::time::error::Elapsed>() {
        return Some(Code::Timeout);
    }
    if error.is::<rustls::Error>() {
        return Some(Code::Tls);
    }
    if let Some(quic) = error.downcast_ref::<quinn::ConnectionError>() {
        match quic {
            quinn::ConnectionError::TimedOut => return Some(Code::Timeout),
            quinn::ConnectionError::TransportError(e)
                if (0x100..0x200).contains(&u64::from(e.code)) =>
            {
                return Some(Code::Tls)
            }
            quinn::ConnectionError::ConnectionClosed(e)
                if (0x100..0x200).contains(&u64::from(e.error_code)) =>
            {
                return Some(Code::Tls)
            }
            quinn::ConnectionError::TransportError(e)
                if e.code == quinn::TransportErrorCode::CONNECTION_REFUSED =>
            {
                return Some(Code::Refused)
            }
            _ => {}
        }
    }
    if let Some(error) = error.downcast_ref::<io::Error>() {
        if let Some(code) = error.get_ref().and_then(|inner| typed_code(inner)) {
            return Some(code);
        }
        use io::ErrorKind::*;
        return match error.kind() {
            TimedOut => Some(Code::Timeout),
            ConnectionRefused => Some(Code::Refused),
            NetworkUnreachable | HostUnreachable | NetworkDown | AddrNotAvailable => {
                Some(Code::Unreachable)
            }
            PermissionDenied => Some(Code::Denied),
            _ => None,
        };
    }
    None
}

/// Annotate a boundary without discarding more specific protocol facts.
pub fn tag(error: impl Into<anyhow::Error>, stage: Stage, fallback: Code) -> anyhow::Error {
    let error = error.into();
    Failure::of(&error, stage, fallback).wrap(error)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chain_text_says_each_link_once() {
        let refused = || io::Error::from(io::ErrorKind::ConnectionRefused);
        // A tagged context: the cause repeats the context's words.
        let error = tag(anyhow::Error::new(refused()).context("connect to 127.0.0.1:1"), Stage::Target, Code::Connect);
        assert_eq!(chain_text(&error), "connect to 127.0.0.1:1: connection refused");
        assert_eq!(error.to_string(), "connect to 127.0.0.1:1");
        // Tagged twice, still once.
        let again = tag(error, Stage::Node, Code::Handshake);
        assert_eq!(chain_text(&again), "connect to 127.0.0.1:1: connection refused");
        // `Failure::error("X")` and a wrap without context.
        assert_eq!(chain_text(&Failure::new(Code::Dns, Stage::Target).error("x.example: no addresses")), "x.example: no addresses");
        assert_eq!(chain_text(&Failure::new(Code::Refused, Stage::Target).wrap(refused())), "connection refused");
        // Different words are all kept.
        assert_eq!(chain_text(&anyhow::anyhow!("inner").context("outer")), "outer: inner");
    }

    #[test]
    fn every_link_keeps_its_type() {
        #[derive(Debug)]
        struct Custom;
        impl std::fmt::Display for Custom { fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result { f.write_str("custom") } }
        impl Error for Custom {}
        // Any error type, the core's own included (`ScriptAbort`, `hyper::Error`): no allowlist.
        let wrapped = Failure::new(Code::Failed, Stage::Target).wrap(anyhow::Error::new(Custom).context("custom step"));
        assert!(wrapped.chain().any(|e| e.is::<Custom>()));
        let leaf = Failure::new(Code::Handshake, Stage::Node).wrap(russh::Error::Disconnect);
        assert!(leaf.chain().any(|e| e.is::<russh::Error>()));
        let io = tag(io::Error::from(io::ErrorKind::TimedOut), Stage::Target, Code::Timeout);
        assert!(io.chain().any(|e| e.is::<io::Error>()));
    }

    #[test]
    fn k4_catalog_is_complete_unique_and_separate_from_notices() {
        let listed: Vec<_> = include_str!("../resources/connection-failure-codes.txt")
            .lines()
            .filter(|s| !s.is_empty() && !s.starts_with('#'))
            .collect();
        let names: Vec<_> = Code::ALL.iter().map(|c| c.name()).collect();
        assert_eq!(listed, names);
        let unique: std::collections::HashSet<_> = names.iter().collect();
        assert_eq!(unique.len(), names.len());
        for code in Code::ALL {
            assert_eq!(
                serde_json::to_string(code).unwrap(),
                format!("\"{}\"", code.name())
            );
            assert!(!crate::problem::Code::ALL
                .iter()
                .any(|c| c.name() == code.name()));
        }
    }

    #[test]
    fn k4_classification_uses_types_and_facts_never_text() {
        for stage in [Stage::Node, Stage::Target] {
            for (kind, code) in [
                (io::ErrorKind::ConnectionRefused, Code::Refused),
                (io::ErrorKind::TimedOut, Code::Timeout),
                (io::ErrorKind::HostUnreachable, Code::Unreachable),
                (io::ErrorKind::PermissionDenied, Code::Denied),
                (io::ErrorKind::UnexpectedEof, Code::Handshake),
            ] {
                let error =
                    anyhow::Error::new(io::Error::new(kind, "DNS TLS timeout authentication"));
                assert_eq!(
                    Failure::of(&error, stage, Code::Handshake),
                    Failure::new(code, stage)
                );
            }
            let error = anyhow::anyhow!(
                "TLS certificate expired, DNS failed, connection refused, timed out"
            );
            assert_eq!(
                Failure::of(&error, stage, Code::Failed),
                Failure::new(Code::Failed, stage)
            );
            let error =
                anyhow::Error::new(io::Error::other(rustls::Error::General("fixture".into())));
            assert_eq!(Failure::of(&error, stage, Code::Failed).code, Code::Tls);
            let tagged = Failure::new(Code::Dns, stage)
                .wrap(io::Error::new(io::ErrorKind::TimedOut, "fixture"));
            assert_eq!(
                Failure::of(
                    &tagged.context("outer wording"),
                    Stage::Node,
                    Code::Handshake
                ),
                Failure::new(Code::Dns, stage)
            );
        }
    }

    #[test]
    fn k4_quic_crypto_alerts_and_timeouts_keep_their_types() {
        for (error, code) in [
            (
                quinn::ConnectionError::TransportError(
                    quinn::TransportErrorCode::crypto(42).into(),
                ),
                Code::Tls,
            ),
            (
                quinn::ConnectionError::TransportError(
                    quinn::TransportErrorCode::CONNECTION_REFUSED.into(),
                ),
                Code::Refused,
            ),
            (quinn::ConnectionError::TimedOut, Code::Timeout),
        ] {
            assert_eq!(
                Failure::of(&anyhow::Error::new(error), Stage::Node, Code::Handshake),
                Failure::new(code, Stage::Node)
            );
        }
    }

    #[test]
    fn k4_io_wrapping_and_relay_boundaries_preserve_codes() {
        let error = Failure::new(Code::Refused, Stage::Target).error("target reply");
        let failure = Failure::of(&error, Stage::Node, Code::Handshake);
        let rebased = Failure::new(failure.code, Stage::Node).wrap(error);
        assert_eq!(
            Failure::of(&rebased, Stage::Target, Code::Failed),
            Failure::new(Code::Refused, Stage::Node)
        );
        let error = io::Error::other(Cause {
            failure: Failure::new(Code::Tls, Stage::Target),
            message: "TLS fixture".into(),
            source: anyhow::anyhow!("fixture"),
        });
        assert_eq!(
            Failure::of_io(&error, Stage::Node),
            Failure::new(Code::Tls, Stage::Target)
        );
    }
}
