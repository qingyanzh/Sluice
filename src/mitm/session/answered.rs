//! Requests answered on this Mac, by `[URL Rewrite]` or `[Map Local]`: listed like the rest, with
//! the entry that answered.
use super::*;
use crate::conns::AppliedRewrite;

impl Session {
    pub(super) async fn answered(&self, asked: HttpExchange, request: Request<Body>, response: Response<Body>) -> Result<Response<Body>> {
        let (parts, body) = response.into_parts();
        // The answer does not depend on where the request was going, only its record does.
        let Ok(origin) = Origin::of(&asked.url) else { return Ok(Response::from_parts(parts, body)) };
        let mut ctx = self.base.child(if origin.https { Proto::Https } else { Proto::Http }).with_url(asked.url.clone());
        ctx.mitm = origin.https;
        let by = asked.rewrites.last().map_or("", |r| r.section);
        let record = self.router.log_answered(&origin.target, &ctx, by).await;
        let exchange = HttpExchange { status: Some(parts.status.as_u16()), response_headers: crate::conns::header_pairs(&parts.headers), ..asked };
        crate::conns::attach_http(record, exchange.clone());
        // The answer does not wait for the upload: it is read beside it, only to be shown.
        if !request.body().is_end_stream() {
            tokio::spawn(read_upload(request.into_body(), exchange.request_body, UPLOAD_TIMEOUT));
        }
        Ok(Response::from_parts(parts, observed(body, exchange.response_body)))
    }
}

const UPLOAD_TIMEOUT: Duration = Duration::from_secs(10);

/// Copies an upload nobody else reads into `kept`, as much of it as the inspector holds. One that is
/// not read to its end is never left looking whole: it could be sent again as if it were.
pub(super) async fn read_upload(mut body: Body, kept: crate::conns::BodyCapture, timeout: Duration) {
    let size = body.size_hint().exact();
    let whole = async {
        while let Some(frame) = body.frame().await {
            let Ok(frame) = frame else { return false };
            if let Some(data) = frame.data_ref() {
                kept.push(data);
            }
            if kept.total() > crate::conns::BODY_PREVIEW as u64 {
                return false;
            }
        }
        true
    };
    if !tokio::time::timeout(timeout, whole).await.unwrap_or(false) {
        kept.cut(size);
    }
}

/// What is known of a request before anything is done with it.
pub(super) fn asked(req: &Request<Body>, url: &str) -> HttpExchange {
    HttpExchange { method: req.method().to_string(), url: url.into(), request_headers: crate::conns::header_pairs(req.headers()), ..Default::default() }
}

pub(super) fn by(section: &'static str, entry: &crate::rewrite::Entry) -> AppliedRewrite {
    AppliedRewrite { section, entry: entry.line.clone() }
}
