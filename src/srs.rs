//! sing-box binary rule sets: https://github.com/SagerNet/sing-box/tree/v1.14.4/common/srs
use std::{io::Read, net::IpAddr};

use anyhow::{anyhow, bail, ensure, Result};

use crate::ruleset::SetData;

const LIMIT: usize = 32 << 20;

struct Reader<'a>(&'a [u8], usize);

impl<'a> Reader<'a> {
    fn take(&mut self, n: usize) -> Result<&'a [u8]> {
        let (data, rest) = self
            .0
            .split_at_checked(n)
            .ok_or_else(|| anyhow!("truncated SRS rule set"))?;
        self.0 = rest;
        Ok(data)
    }

    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn count(&mut self) -> Result<usize> {
        let mut value = 0u64;
        for shift in (0..70).step_by(7) {
            let byte = self.byte()?;
            ensure!(shift < 63 || byte <= 1, "invalid SRS varint");
            value |= u64::from(byte & 127) << shift;
            if byte < 128 {
                ensure!(value <= LIMIT as u64, "SRS list exceeds size limit");
                return Ok(value as usize);
            }
        }
        bail!("invalid SRS varint")
    }

    fn bytes(&mut self) -> Result<&'a [u8]> {
        let size = self.count()?;
        self.take(size)
    }

    fn string(&mut self) -> Result<&'a str> {
        Ok(std::str::from_utf8(self.bytes()?)?)
    }

    fn words(&mut self) -> Result<&'a [u8]> {
        let count = self.count()?;
        self.take(count * 8)
    }

    fn ip(&mut self) -> Result<IpAddr> {
        match self.bytes()? {
            bytes if bytes.len() == 4 => Ok(IpAddr::from(<[u8; 4]>::try_from(bytes)?)),
            bytes if bytes.len() == 16 => Ok(IpAddr::from(<[u8; 16]>::try_from(bytes)?)),
            _ => bail!("invalid SRS IP address"),
        }
    }

    fn domains(&mut self, data: &mut SetData) -> Result<()> {
        ensure!(self.byte()? == 0, "unsupported SRS domain trie version");
        let leaves = self.words()?;
        let edges = self.words()?;
        let labels = self.bytes()?;
        ensure!(
            labels.len() <= 4 << 20,
            "SRS domain trie exceeds size limit"
        );
        let bit = |bitmap: &[u8], i: usize| -> Result<bool> {
            let byte = bitmap
                .get((i / 64) * 8 + 7 - (i % 64) / 8)
                .ok_or_else(|| anyhow!("truncated SRS domain trie"))?;
            Ok(byte & (1 << (i % 8)) != 0)
        };
        // LOUDS stores each node's children in breadth-first order. Every zero
        // adds an edge; each one terminates a node's list of children.
        let mut parents = Vec::with_capacity(labels.len());
        let mut cursor = 0;
        for node in 0..=labels.len() {
            ensure!(node <= parents.len(), "unreachable node in SRS domain trie");
            if node / 8 < leaves.len() && bit(leaves, node)? {
                let mut key = Vec::new();
                let mut current = node;
                while current > 0 {
                    ensure!(key.len() < 1024, "SRS domain name too long");
                    key.push(labels[current - 1]);
                    current = parents[current - 1];
                }
                // The producer reverses Unicode scalars, then encodes UTF-8.
                self.1 += key.len();
                ensure!(self.1 <= LIMIT, "SRS expanded domains exceed size limit");
                key.reverse();
                let name: String = std::str::from_utf8(&key)?.chars().rev().collect();
                ensure!(!name.is_empty(), "empty name in SRS domain trie");
                if let Some(suffix) = name.strip_prefix('\n') {
                    data.suffix.insert(suffix.to_ascii_lowercase());
                } else if let Some(suffix) = name.strip_prefix('\r') {
                    data.raw_suffix.push(suffix.to_ascii_lowercase());
                } else {
                    data.exact.insert(name.to_ascii_lowercase());
                }
            }
            while !bit(edges, cursor)? {
                ensure!(parents.len() < labels.len(), "invalid SRS domain trie");
                parents.push(node);
                cursor += 1;
            }
            cursor += 1;
        }
        ensure!(parents.len() == labels.len(), "incomplete SRS domain trie");
        Ok(())
    }

    fn ranges(&mut self, data: &mut SetData) -> Result<()> {
        ensure!(self.byte()? == 1, "unsupported SRS address set version");
        let count = u64::from_be_bytes(self.take(8)?.try_into()?);
        ensure!(
            count <= (self.0.len() / 10) as u64,
            "invalid SRS address range count"
        );
        for _ in 0..count {
            let (start, end) = (self.ip()?, self.ip()?);
            ensure!(
                start.is_ipv4() == end.is_ipv4() && start <= end,
                "invalid SRS IP range"
            );
            data.ip_ranges.push((start, end));
        }
        Ok(())
    }
}

/// Loads destination-only rule sets. Complex sets must fail closed until their
/// match conditions can be represented with the same semantics.
pub(crate) fn parse(bytes: &[u8]) -> Result<SetData> {
    ensure!(
        bytes.starts_with(b"SRS") && matches!(bytes.get(3), Some(1..=4)),
        "unsupported sing-box SRS header"
    );
    let mut plaintext = Vec::new();
    flate2::read::ZlibDecoder::new(&bytes[4..])
        .take(LIMIT as u64 + 1)
        .read_to_end(&mut plaintext)?;
    ensure!(plaintext.len() <= LIMIT, "SRS rule set exceeds size limit");
    let mut input = Reader(&plaintext, 0);
    let mut data = SetData::default();
    let count = input.count()?;
    for _ in 0..count {
        ensure!(
            input.byte()? == 0,
            "logical rules within SRS are not supported"
        );
        loop {
            match input.byte()? {
                2 => input.domains(&mut data)?,
                3 => {
                    for _ in 0..input.count()? {
                        data.keyword.push(input.string()?.to_ascii_lowercase());
                    }
                }
                4 => {
                    for _ in 0..input.count()? {
                        data.regex.push(regex::Regex::new(input.string()?)?);
                    }
                }
                6 => input.ranges(&mut data)?,
                255 => {
                    ensure!(
                        input.byte()? == 0,
                        "inverted rules within SRS are not supported"
                    );
                    break;
                }
                key => bail!("unsupported condition {key} within SRS"),
            }
        }
    }
    ensure!(input.0.is_empty(), "trailing data in SRS rule set");
    Ok(data)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    fn trie() -> Vec<u8> {
        let mut bytes = vec![0, 1]; // version; leaf words
        bytes.extend(2u64.to_be_bytes()); // node 1 is a leaf
        bytes.push(1); // edge words
        bytes.extend(6u64.to_be_bytes()); // root child, end root, end child
        bytes.extend([1, b'A']); // labels
        bytes
    }

    #[test]
    fn domain_tries_share_an_expansion_budget() {
        let bytes = trie();
        let mut reader = Reader(&bytes, 0);
        let mut data = SetData::default();
        reader.domains(&mut data).unwrap();
        assert!(data.match_domain("a"));
        assert_eq!(reader.1, 1);
        let mut exhausted = Reader(&bytes, LIMIT);
        assert!(exhausted.domains(&mut SetData::default()).is_err());
    }

    #[test]
    fn compressed_rules_are_bounded_and_reject_truncation_and_trailing_data() {
        let mut body = vec![1, 0, 2]; // one simple rule, domain item
        body.extend(trie());
        body.extend([255, 0]);
        let encode = |bytes: &[u8]| {
            let mut out = b"SRS\x04".to_vec();
            let mut zlib = flate2::write::ZlibEncoder::new(Vec::new(), flate2::Compression::fast());
            zlib.write_all(bytes).unwrap();
            out.extend(zlib.finish().unwrap());
            out
        };
        assert!(parse(&encode(&body)).unwrap().match_domain("a"));
        assert!(parse(&encode(&body[..body.len() - 1])).is_err());
        body.push(0);
        assert!(parse(&encode(&body)).is_err());
        assert!(Reader(&[255; 10], 0).count().is_err());
    }
}
