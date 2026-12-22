//! DNS messages: reading questions and answers and building queries and replies.

use super::*;

pub(super) struct Question {
    pub(super) id: u16,
    pub(super) name: String,
    pub(super) qtype: u16,
    pub(super) end: usize,
}

pub(super) fn be16(p: &[u8], at: usize) -> Option<u16> {
    Some(u16::from_be_bytes([*p.get(at)?, *p.get(at + 1)?]))
}

pub(super) fn be32(p: &[u8], at: usize) -> Option<u32> {
    Some(u32::from_be_bytes(p.get(at..at + 4)?.try_into().ok()?))
}

pub(super) fn parse_question(p: &[u8]) -> Option<Question> {
    if p.len() < 12 || p[2] & 0x80 != 0 || be16(p, 4)? != 1 {
        return None;
    }
    let mut pos = 12;
    let mut labels = Vec::new();
    loop {
        let len = *p.get(pos)? as usize;
        pos += 1;
        if len == 0 {
            break;
        }
        if len & 0xC0 != 0 {
            return None;
        }
        labels.push(String::from_utf8_lossy(p.get(pos..pos + len)?).to_ascii_lowercase());
        pos += len;
    }
    let qtype = be16(p, pos)?;
    be16(p, pos + 2)?;
    Some(Question { id: be16(p, 0)?, name: labels.join("."), qtype, end: pos + 4 })
}

/// An answer to `query` with the addresses of the asked-for family among `ips`.
pub(super) fn build_response(query: &[u8], q: &Question, ips: &[IpAddr], ttl: u32) -> Vec<u8> {
    let answers: Vec<&IpAddr> = ips.iter().filter(|ip| matches!((q.qtype, ip), (TYPE_A, IpAddr::V4(_)) | (TYPE_AAAA, IpAddr::V6(_)))).collect();
    let rd = query[2] & 0x01;
    let mut out = Vec::with_capacity(q.end + 28 * answers.len());
    out.extend_from_slice(&q.id.to_be_bytes());
    out.extend_from_slice(&[0x80 | rd, 0x80]);
    out.extend_from_slice(&[0, 1]);
    out.extend_from_slice(&(answers.len() as u16).to_be_bytes());
    out.extend_from_slice(&[0, 0, 0, 0]);
    out.extend_from_slice(&query[12..q.end]);
    for ip in answers {
        out.extend_from_slice(&[0xC0, 0x0C]);
        out.extend_from_slice(&q.qtype.to_be_bytes());
        out.extend_from_slice(&[0, 1]);
        out.extend_from_slice(&ttl.to_be_bytes());
        match ip {
            IpAddr::V4(v4) => {
                out.extend_from_slice(&[0, 4]);
                out.extend_from_slice(&v4.octets());
            }
            IpAddr::V6(v6) => {
                out.extend_from_slice(&[0, 16]);
                out.extend_from_slice(&v6.octets());
            }
        }
    }
    out
}

/// A recursive query for `name`/`qtype` with a random id.
pub(super) fn build_query(name: &str, qtype: u16) -> Result<(u16, Vec<u8>)> {
    let id: u16 = rand::thread_rng().gen();
    let mut q = Vec::with_capacity(32 + name.len());
    q.extend_from_slice(&id.to_be_bytes());
    q.extend_from_slice(&[0x01, 0x00, 0, 1, 0, 0, 0, 0, 0, 0]);
    for label in name.trim_end_matches('.').split('.') {
        if label.is_empty() || label.len() > 63 {
            bail!("invalid domain {name:?}");
        }
        q.push(label.len() as u8);
        q.extend_from_slice(label.as_bytes());
    }
    q.extend_from_slice(&[0]);
    q.extend_from_slice(&qtype.to_be_bytes());
    q.extend_from_slice(&[0, 1]);
    Ok((id, q))
}

pub(super) fn skip_name(p: &[u8], mut pos: usize) -> Option<usize> {
    loop {
        let b = *p.get(pos)?;
        if b == 0 {
            return Some(pos + 1);
        }
        if b & 0xC0 == 0xC0 {
            return Some(pos + 2);
        }
        pos += 1 + b as usize;
    }
}

/// One resource record: where its TTL sits in the message, plus its type and data.
pub(super) struct Record<'a> {
    pub(super) rtype: u16,
    pub(super) ttl_at: usize,
    pub(super) data: &'a [u8],
}

/// The answer, authority and additional records of a response.
pub(super) fn records(p: &[u8]) -> Option<(u16, Vec<Record<'_>>)> {
    let (qd, an, ns, ar) = (be16(p, 4)?, be16(p, 6)?, be16(p, 8)?, be16(p, 10)?);
    let mut pos = 12;
    for _ in 0..qd {
        pos = skip_name(p, pos)? + 4;
    }
    let mut out = Vec::new();
    for _ in 0..an as usize + ns as usize + ar as usize {
        pos = skip_name(p, pos)?;
        let (rtype, rdlen) = (be16(p, pos)?, be16(p, pos + 8)? as usize);
        out.push(Record { rtype, ttl_at: pos + 4, data: p.get(pos + 10..pos + 10 + rdlen)? });
        pos += 10 + rdlen;
    }
    Some((an, out))
}

pub(super) fn answer_ips(p: &[u8]) -> Vec<IpAddr> {
    let Some((an, recs)) = records(p) else { return Vec::new() };
    recs.iter()
        .take(an as usize)
        .filter_map(|r| match (r.rtype, r.data.len()) {
            (TYPE_A, 4) => Some(IpAddr::from(<[u8; 4]>::try_from(r.data).ok()?)),
            (TYPE_AAAA, 16) => Some(IpAddr::from(<[u8; 16]>::try_from(r.data).ok()?)),
            _ => None,
        })
        .collect()
}

pub(super) fn parse_a_records(p: &[u8], id: u16) -> Option<Vec<IpAddr>> {
    // A truncated datagram (fewer than three bytes) is not a response; it must not index past the end.
    if be16(p, 0)? != id || *p.get(2)? & 0x80 == 0 {
        return None;
    }
    Some(answer_ips(p).into_iter().filter(IpAddr::is_ipv4).collect())
}

/// How long a response may be cached: its smallest record TTL, or [`NEGATIVE_TTL`]
/// when it has no answers. `None` for errors other than NXDOMAIN and for TTL 0.
pub(super) fn cache_ttl(p: &[u8]) -> Option<u32> {
    let rcode = *p.get(3)? & 0x0F;
    if rcode != 0 && rcode != 3 {
        return None;
    }
    let (an, recs) = records(p)?;
    let ttls = recs.iter().filter(|r| r.rtype != TYPE_OPT).map(|r| be32(p, r.ttl_at).unwrap_or(0));
    let ttl = if an == 0 { ttls.min().unwrap_or(NEGATIVE_TTL).min(NEGATIVE_TTL) } else { ttls.min()? };
    (ttl > 0).then_some(ttl.min(MAX_TTL))
}

/// Lowers every TTL in a cached response by the seconds it has spent in the cache.
pub(super) fn age_ttls(p: &mut [u8], elapsed: u32) {
    let Some((_, recs)) = records(p) else { return };
    let spots: Vec<usize> = recs.iter().filter(|r| r.rtype != TYPE_OPT).map(|r| r.ttl_at).collect();
    for at in spots {
        let ttl = be32(p, at).unwrap_or(0).saturating_sub(elapsed).max(1);
        p[at..at + 4].copy_from_slice(&ttl.to_be_bytes());
    }
}

pub(super) fn type_name(t: u16) -> String {
    match t {
        1 => "A".into(),
        2 => "NS".into(),
        5 => "CNAME".into(),
        6 => "SOA".into(),
        12 => "PTR".into(),
        15 => "MX".into(),
        16 => "TXT".into(),
        28 => "AAAA".into(),
        33 => "SRV".into(),
        65 => "HTTPS".into(),
        t => format!("TYPE{t}"),
    }
}

// ---------------------------------------------------------------- upstreams

/// Whether `response` answers the question of `query`: one question, the same name
/// (ignoring ASCII case), type and class.
pub(super) fn same_question(query: &[u8], response: &[u8]) -> bool {
    let Some(end) = question_end(query) else { return false };
    response.len() >= end && query.get(4..6) == response.get(4..6) && query[12..end].eq_ignore_ascii_case(&response[12..end])
}

/// `response` cut to its header and question with TC set (RFC 1035 4.2.1): what to send
/// when the full answer does not fit in one UDP datagram, so the client retries over TCP.
pub fn truncated(response: &[u8]) -> Vec<u8> {
    let end = question_end(response).unwrap_or(response.len().min(12));
    let mut out = response[..end].to_vec();
    if out.len() >= 12 {
        out[2] |= 0x02;
        out[6..12].fill(0);
    }
    out
}

/// End offset of the single question that follows the header.
pub(super) fn question_end(message: &[u8]) -> Option<usize> {
    if message.len() < 12 || message[4..6] != [0, 1] {
        return None;
    }
    let mut at = 12;
    loop {
        let len = *message.get(at)? as usize;
        if len == 0 {
            at += 1;
            break;
        }
        if len & 0xc0 != 0 {
            return None;
        }
        at += 1 + len;
    }
    let end = at + 4;
    (end <= message.len()).then_some(end)
}
