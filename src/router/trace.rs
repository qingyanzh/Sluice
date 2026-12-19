//! `GET /v1/trace`: everything that decides one request, in the order it happens.
//!
//! The outbound mode, the rule that matched (and its place in the list), the chain through
//! policy groups down to the node and the node's server, the egress guard that took part,
//! whether HTTPS to this host would be decrypted, and, given the request URL, the URL rewrite,
//! local map and request/response scripts that would apply. Read-only: it runs under
//! `preview_route`, so no selection or connection state changes.
use serde_json::{json, Value};

use super::*;

impl Router {
    pub async fn trace(&self, target: &Target, ctx: &ConnInfo, url: Option<&str>) -> Result<Value> {
        let decision = preview_route(self.decide_with(target, ctx)).await?;
        let mode = self.mode();
        // The rule the list picks, and where it sits; the outbound mode or a guard may have
        // overridden it, which `decided_by` says.
        let rule = preview_route(self.match_rule(target, ctx)).await;
        let index = self.rules.iter().position(|r| std::ptr::eq(r, rule));
        let decided_by = match decision.rule.as_str() {
            "DIRECT-MODE" | "GLOBAL-MODE" => "outbound-mode",
            _ if decision.guard.is_some() => "egress-guard",
            _ => "rule",
        };
        let node = decision.path.last().cloned().unwrap_or_default();
        let server = self.proxy_targets.get(&node).map(|t| t.to_string());
        let host = ctx.sniffed_domain.clone().or(match &target.host {
            Host::Domain(name) => Some(name.clone()),
            Host::Ip(ip) => Some(ip.to_string()),
        });
        let decrypt = match (self.mitm(), host.as_deref()) {
            (Some(mitm), Some(host)) => mitm.matches(host, target.port),
            _ => false,
        };
        let http = url.map(|url| {
            let rewrites = self.rewrites();
            let rewrite = match rewrites.rewrite_url(url) {
                crate::rewrite::UrlOutcome::Pass => Value::Null,
                crate::rewrite::UrlOutcome::Redirect(code, to) => json!({"kind": code.to_string(), "to": to}),
                crate::rewrite::UrlOutcome::Reject(how) => json!({"kind": "reject", "answer": format!("{how:?}")}),
                crate::rewrite::UrlOutcome::Rewritten(to) => json!({"kind": "header", "to": to}),
            };
            json!({
                "url": url,
                "url_rewrite": rewrite,
                "map_local": rewrites.local.iter().any(|map| map.matches(url)),
                "request_script": self.scripts.first_http("http-request", url).map(|s| s.name.clone()),
                "response_script": self.scripts.first_http("http-response", url).map(|s| s.name.clone()),
            })
        });
        Ok(json!({
            "target": target.to_string(),
            "sniffed": ctx.sniffed_domain,
            "mode": mode.name(),
            "decided_by": decided_by,
            "rule": {
                "text": decision.rule,
                "index": if decided_by == "rule" { index.map(|i| i + 1) } else { None },
                "of": self.rules.len(),
                "list_picks": rule.to_string(),
                "list_policy": rule.policy,
            },
            "guard": decision.guard.map(|i| self.guard.config.defs[i].name.clone()),
            "policy": decision.policy,
            "path": decision.path,
            "outbound": decision.outbound,
            "server": server,
            "process": decision.process,
            "transport": {
                "udp_capability": self.udp_capability(&decision.outbound,target.port),
                "udp_mode": decision.guard.map(|i| { let d=&self.guard.config.defs[i]; if d.quic_only {"quic"} else if d.udp {"allow"} else {"block"} }),
                "udp_exit": decision.guard.map(|i| self.guard.datagram_status(i,&decision.outbound)),
                "tcp_fingerprint": if self.is_proxy(&decision.outbound) {"outbound_managed"} else {"local"},
                "ech": if decrypt {"mitm"} else if self.guard.config.local_dns { if self.guard.config.ech {"proxy_https"} else {"local_only"} } else {"resolver"}
            },
            "decrypt": decrypt,
            "http": http,
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::config::Config;

    #[tokio::test]
    async fn a_trace_names_the_rule_the_chain_the_server_and_the_http_steps() {
        let cfg = Config::parse(
            "[Proxy]\nHK = ss, hk.example, 8388, encrypt-method=aes-128-gcm, password=pw\n\
            [Proxy Group]\nProxy = select, Region\nRegion = select, HK\n\
            [Rule]\nDOMAIN,other.test,DIRECT\nDOMAIN-SUFFIX,example.com,Proxy\nFINAL,DIRECT\n\
            [URL Rewrite]\n^https://example\\.com/ads _ reject-dict\n",
        )
        .unwrap();
        let router = Router::new(&cfg).unwrap();
        let target = Target::new("www.example.com", 443);
        let trace = router.trace(&target, &ConnInfo::default(), Some("https://example.com/ads/1")).await.unwrap();
        assert_eq!(trace["decided_by"], "rule");
        assert_eq!(trace["rule"]["index"], 2);
        assert_eq!(trace["rule"]["of"], 3);
        assert_eq!(trace["path"], json!(["Proxy", "Region", "HK"]));
        assert_eq!(trace["outbound"], "HK");
        assert_eq!(trace["server"], "hk.example:8388");
        assert_eq!(trace["decrypt"], false);
        assert_eq!(trace["http"]["url_rewrite"]["kind"], "reject");
        assert_eq!(trace["http"]["map_local"], false);
        // The outbound mode overrides the list, and the trace says so.
        router.set_mode(Mode::Direct);
        let trace = router.trace(&target, &ConnInfo::default(), None).await.unwrap();
        assert_eq!((trace["decided_by"].as_str(), trace["outbound"].as_str()), (Some("outbound-mode"), Some("DIRECT")));
        assert!(trace["rule"]["index"].is_null() && trace["rule"]["list_policy"] == "Proxy");
        assert!(trace["http"].is_null());
    }
}
