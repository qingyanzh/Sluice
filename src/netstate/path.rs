//! The network path's fixed vocabulary and its one verdict. Layers, states, sources and reason codes are closed tables, listed in
//! `resources/network-path.txt` for the app's decoder; `tests::the_path_tables_match_the_contract`
//! keeps the two the same. Layer states and the verdict are built here and in `netstate` only.
use serde_json::{json, Value};

macro_rules! table {
    ($(#[$doc:meta])* $name:ident { $($(#[$vdoc:meta])* $variant:ident = $text:literal),* $(,)? }) => {
        $(#[$doc])*
        #[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
        pub enum $name { $($(#[$vdoc])* $variant,)* }
        impl $name {
            pub const ALL: &'static [Self] = &[$(Self::$variant,)*];
            pub fn name(self) -> &'static str { match self { $(Self::$variant => $text,)* } }
        }
    };
}

table! {
    /// The path from this Mac outwards, bottom first. Targets (the fifth layer) are reported
    /// per site by K3/K4 and never enter the verdict.
    Layer { Link = "link", Captive = "captive", Internet = "internet", Exit = "exit" }
}

table! {
    LayerState { Ok = "ok", Failed = "failed", Unknown = "unknown" }
}

table! {
    /// Where a layer's state comes from.
    Source {
        /// The primary physical service and its router in the dynamic store.
        DynamicStore = "dynamic_store",
        /// The plain-HTTP web-login check over the physical interface.
        DirectHttp = "direct_http",
        /// First hops of Sluice's own connections (direct targets and node servers).
        OwnConnection = "own_connection",
        /// netstate's own TCP handshakes with public anycast addresses.
        DirectProbe = "direct_probe",
        /// Real connections through the fallback node (K1, `stats::quality`).
        Quality = "quality",
        /// The on-demand check through the fallback node (`services::Checker`).
        ExitCheck = "exit_check",
    }
}

table! {
    /// Reasons for the link, captive and internet layers; only in `path`, never a problem.
    /// The exit layer uses K4's `connection.*` codes.
    Reason {
        NoRouter = "network.no_router",
        CaptiveRedirect = "network.captive_redirect",
        CaptiveRewrite = "network.captive_rewrite",
        InternetSilent = "network.internet_silent",
    }
}

/// Why a layer failed: one of netstate's own reasons, or K4's code for a node.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Code {
    Network(Reason),
    Connection(crate::connection_failure::Code),
}

impl Code {
    pub fn name(self) -> &'static str {
        match self {
            Code::Network(r) => r.name(),
            Code::Connection(c) => c.name(),
        }
    }
}

/// One layer as the API shows it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct LayerReport {
    pub layer: Layer,
    pub state: LayerState,
    pub source: Source,
    pub code: Option<Code>,
    /// The exit layer's node; failures there are at the node stage.
    pub node: Option<String>,
}

impl LayerReport {
    pub(super) fn new(layer: Layer, state: LayerState, source: Source) -> Self {
        LayerReport { layer, state, source, code: None, node: None }
    }

    pub(super) fn because(mut self, code: Code) -> Self {
        self.code = Some(code);
        self
    }
}

/// The one conclusion: the lowest failed layer; an unknown layer below a failure is what is
/// being confirmed instead (a node failure is never reported while the network is unproven);
/// an unknown exit alone is no problem.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Verdict {
    pub layer: Option<Layer>,
    pub state: LayerState,
}

pub fn verdict(layers: &[LayerReport]) -> Verdict {
    let mut unknown = None;
    for report in layers {
        match report.state {
            LayerState::Failed => {
                return match unknown {
                    Some(layer) => Verdict { layer: Some(layer), state: LayerState::Unknown },
                    None => Verdict { layer: Some(report.layer), state: LayerState::Failed },
                }
            }
            LayerState::Unknown => {
                unknown.get_or_insert(report.layer);
            }
            LayerState::Ok => {}
        }
    }
    match unknown {
        Some(layer) if layer != Layer::Exit => Verdict { layer: Some(layer), state: LayerState::Unknown },
        _ => Verdict { layer: None, state: LayerState::Ok },
    }
}

/// `/v1/status`'s `path` and the `connectivity` event's.
pub fn json(generation: u64, layers: &[(LayerReport, u64)]) -> Value {
    let reports: Vec<LayerReport> = layers.iter().map(|(r, _)| r.clone()).collect();
    let verdict = verdict(&reports);
    json!({
        "generation": generation,
        "verdict": { "layer": verdict.layer.map(Layer::name), "state": verdict.state.name() },
        "layers": layers.iter().map(|(r, since_ms)| {
            let mut layer = json!({ "layer": r.layer.name(), "state": r.state.name(), "since_ms": since_ms, "source": r.source.name() });
            if let Some(code) = r.code {
                layer["code"] = code.name().into();
                if let Code::Connection(_) = code { layer["stage"] = crate::connection_failure::Stage::Node.name().into(); }
            }
            if let Some(node) = &r.node { layer["node"] = node.clone().into(); }
            layer
        }).collect::<Vec<_>>(),
    })
}

/// What the web-login check saw.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CaptiveAnswer {
    /// The expected page: no login in the way of plain HTTP.
    Clear,
    /// Redirected (`CaptiveRedirect`) or another page (`CaptiveRewrite`).
    Portal(Reason),
    /// No answer at all: says nothing about a login page.
    Silent,
}

/// The host and page of the web-login check, and what its page says.
pub const CAPTIVE_HOST: &str = "captive.apple.com";
pub const CAPTIVE_PATH: &str = "/hotspot-detect.html";
const CAPTIVE_MARK: &[u8] = b"success";

/// Where a login page sends the browser: the host of a redirect's `Location` or of a page's
/// `<meta http-equiv="refresh" content="0;url=…">`, when it names one (an absolute http or
/// https address). A relative one stays on the host that answered, which the pass has already.
pub fn portal_location(response: &[u8]) -> Option<String> {
    let text = String::from_utf8_lossy(&response[..response.len().min(16 * 1024)]);
    let lower = text.to_ascii_lowercase();
    let target = lower
        .lines()
        .take_while(|l| !l.trim().is_empty())
        .position(|l| l.starts_with("location:"))
        .and_then(|i| text.lines().nth(i))
        .map(|l| l["location:".len()..].trim().to_string())
        .or_else(|| {
            let at = lower.find("http-equiv=\"refresh\"").or_else(|| lower.find("http-equiv='refresh'"))?;
            let url = lower[at..].find("url=")? + at + 4;
            let end = text[url..].find(['"', '\'', '>', ' ']).map_or(text.len(), |e| url + e);
            Some(text[url..end].to_string())
        })?;
    let url = url::Url::parse(&target).ok().filter(|u| matches!(u.scheme(), "http" | "https"))?;
    url.host_str().map(|h| h.trim_start_matches('[').trim_end_matches(']').to_string())
}

/// Reads a raw HTTP/1 response to the web-login check.
pub fn classify_captive(response: &[u8]) -> CaptiveAnswer {
    if response.is_empty() {
        return CaptiveAnswer::Silent;
    }
    let head_end = response.windows(4).position(|w| w == b"\r\n\r\n");
    let line_end = response.iter().position(|&b| b == b'\n').unwrap_or(response.len());
    let status = std::str::from_utf8(&response[..line_end])
        .ok()
        .and_then(|line| line.strip_prefix("HTTP/1."))
        .and_then(|rest| rest.get(2..5))
        .and_then(|code| code.parse::<u16>().ok());
    match status {
        Some(300..=399) => CaptiveAnswer::Portal(Reason::CaptiveRedirect),
        Some(200) => {
            let body = head_end.map_or(&[][..], |end| &response[end + 4..]);
            if body.to_ascii_lowercase().windows(CAPTIVE_MARK.len()).any(|w| w == CAPTIVE_MARK) {
                CaptiveAnswer::Clear
            } else {
                CaptiveAnswer::Portal(Reason::CaptiveRewrite)
            }
        }
        // The standard "log in first" status.
        Some(511) => CaptiveAnswer::Portal(Reason::CaptiveRewrite),
        // A block page (403, a proxy's 407), a server error or not HTTP at all says something is
        // in the way, not that a login would remove it: no evidence either way.
        _ => CaptiveAnswer::Silent,
    }
}
