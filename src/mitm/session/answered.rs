//! Requests answered on this Mac, by `[URL Rewrite]` or `[Map Local]`: listed like the rest, with
//! the entry that answered.
use super::*;
use crate::conns::AppliedRewrite;

impl Session {
    pub(super) async fn answered(&self, asked: HttpExchange, response: Response<Body>) -> Result<Response<Body>> {
        let (parts, body) = response.into_parts();
        // The answer does not depend on where the request was going, only its record does.
        let Ok(origin) = Origin::of(&asked.url) else { return Ok(Response::from_parts(parts, body)) };
        let mut ctx = self.base.child(if origin.https { Proto::Https } else { Proto::Http }).with_url(asked.url.clone());
        ctx.mitm = origin.https;
        let by = asked.rewrites.last().map_or("", |r| r.section);
        let record = self.router.log_answered(&origin.target, &ctx, by).await;
        let exchange = HttpExchange { status: Some(parts.status.as_u16()), response_headers: crate::conns::header_pairs(&parts.headers), ..asked };
        crate::conns::attach_http(record, exchange.clone());
        Ok(Response::from_parts(parts, observed(body, exchange.response_body)))
    }
}

/// What is known of a request before anything is done with it.
pub(super) fn asked(req: &Request<Body>, url: &str) -> HttpExchange {
    let exchange =
        HttpExchange { method: req.method().to_string(), url: url.into(), request_headers: crate::conns::header_pairs(req.headers()), ..Default::default() };
    if let Some(size) = req.body().size_hint().exact().filter(|size| *size > 0) {
        // An answer from here leaves the upload unread: its size stays, so it does not pass for empty.
        exchange.request_body.unread(size);
    }
    exchange
}

pub(super) fn by(section: &'static str, entry: &crate::rewrite::Entry) -> AppliedRewrite {
    AppliedRewrite { section, entry: entry.line.clone() }
}
