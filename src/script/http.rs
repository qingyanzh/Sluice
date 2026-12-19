//! HTTP value conversion and validated patches. Invalid results have no partial effect.
use super::ScriptConfig;
use anyhow::{bail, ensure, Result};
use http::{HeaderMap, HeaderName, HeaderValue};
use serde_json::{json, Value};
pub fn headers_value(headers: &HeaderMap, full: bool) -> Value {
    let mut out = serde_json::Map::new();
    for name in headers.keys() {
        let values: Vec<_> = headers.get_all(name).iter().map(|v| v.to_str().unwrap_or("")).collect();
        out.insert(name.to_string(), if full { json!(values) } else { json!(values.join(", ")) });
    }
    Value::Object(out)
}
pub fn body_value(bytes: &[u8], script: &ScriptConfig) -> Value {
    if script.binary_body_mode {
        json!(bytes)
    } else {
        json!(String::from_utf8_lossy(bytes))
    }
}
/// Headers a script may hand back, and their total size: an invalid or oversized patch is an
/// error (the message is left as it was), never a panic in `HeaderMap`.
const MAX_PATCH_HEADERS: usize = 1000;
const MAX_PATCH_BYTES: usize = 256 * 1024;

pub fn patched_headers(value: &Value) -> Result<HeaderMap> {
    let mut headers = HeaderMap::new();
    let (mut count, mut bytes) = (0usize, 0usize);
    for (name, value) in value.as_object().ok_or_else(|| anyhow::anyhow!("headers must be an object"))? {
        let name = HeaderName::from_bytes(name.as_bytes())?;
        let values = if let Some(values) = value.as_array() { values.clone() } else { vec![value.clone()] };
        for value in values {
            let value = HeaderValue::from_str(value.as_str().ok_or_else(|| anyhow::anyhow!("header value must be text"))?)?;
            count += 1;
            bytes += name.as_str().len() + value.len();
            ensure!(count <= MAX_PATCH_HEADERS && bytes <= MAX_PATCH_BYTES, "script result has too many headers");
            headers.try_append(name.clone(), value)?;
        }
    }
    Ok(headers)
}
pub fn patched_body(value: &Value, max: usize) -> Result<Vec<u8>> {
    let bytes = match value {
        Value::String(s) => s.as_bytes().to_vec(),
        Value::Array(v) => {
            v.iter().map(|n| n.as_u64().filter(|n| *n <= 255).map(|n| n as u8).ok_or_else(|| anyhow::anyhow!("invalid binary body"))).collect::<Result<_>>()?
        }
        _ => bail!("body must be text or bytes"),
    };
    ensure!(bytes.len() <= max, "script result body exceeds max-size");
    Ok(bytes)
}
pub fn decoded_body(bytes: &[u8], encoding: Option<&str>, max: usize) -> Result<Vec<u8>> {
    use std::io::Read;
    let decoder: Box<dyn Read + '_> = match encoding {
        Some("gzip") => Box::new(flate2::read::GzDecoder::new(bytes)),
        Some("deflate") => Box::new(flate2::read::ZlibDecoder::new(bytes)),
        None | Some("identity") => return Ok(bytes.to_vec()),
        _ => bail!("unsupported response encoding"),
    };
    let mut out = Vec::new();
    decoder.take(max as u64 + 1).read_to_end(&mut out)?;
    ensure!(out.len() <= max, "decoded body exceeds max-size");
    Ok(out)
}

#[cfg(test)]
mod patch_tests {
    #[test]
    fn a_huge_header_patch_is_an_error_not_a_panic() {
        let many: serde_json::Map<String, serde_json::Value> = (0..33_000).map(|i| (format!("x-h{i}"), serde_json::json!("v"))).collect();
        assert!(super::patched_headers(&serde_json::Value::Object(many)).is_err());
        assert!(super::patched_headers(&serde_json::json!({"x-a": ["1", "2"]})).unwrap().get_all("x-a").iter().count() == 2);
    }
}
