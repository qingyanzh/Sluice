//! mihomo `.mrs` rule sets (MRSv1). The file is a zstd stream: `MRS\x01`, a behavior byte
//! (0 domain, 1 IP CIDR), a big-endian entry count, a length-prefixed reserved block, then
//! the set. An IP set is a list of 16-byte address ranges. A domain set is a level-order
//! succinct trie over reversed domains, where `+` stands for "this domain and anything
//! below it" and `*` for exactly one label.
use std::io::Read;
use std::net::{IpAddr, Ipv6Addr};

use anyhow::{anyhow, bail, ensure, Result};

use crate::ruleset::SetData;

/// Decompressed size accepted from one rule set.
const LIMIT: u64 = 64 << 20;

struct Reader(Vec<u8>, usize);

impl Reader {
    fn take(&mut self, n: usize) -> Result<&[u8]> {
        let end = self.1.checked_add(n).filter(|end| *end <= self.0.len()).ok_or_else(|| anyhow!("truncated MRS rule set"))?;
        let data = &self.0[self.1..end];
        self.1 = end;
        Ok(data)
    }

    fn byte(&mut self) -> Result<u8> {
        Ok(self.take(1)?[0])
    }

    fn u64(&mut self) -> Result<u64> {
        Ok(u64::from_be_bytes(self.take(8)?.try_into()?))
    }

    /// A non-negative int64 length, bounded by what is left.
    fn length(&mut self, unit: usize) -> Result<usize> {
        let value = self.u64()?;
        ensure!(value < 1 << 62, "invalid MRS length");
        let value = value as usize;
        ensure!(value.checked_mul(unit).is_some_and(|bytes| bytes <= self.0.len() - self.1), "truncated MRS rule set");
        Ok(value)
    }
}

pub fn parse(bytes: &[u8]) -> Result<SetData> {
    let mut decoded = Vec::new();
    ruzstd::decoding::StreamingDecoder::new_with_max_window_size(bytes, LIMIT)
        .map_err(|e| anyhow!("MRS is not zstd data: {e}"))?
        .take(LIMIT + 1)
        .read_to_end(&mut decoded)?;
    ensure!((decoded.len() as u64) <= LIMIT, "MRS rule set exceeds size limit");
    let mut r = Reader(decoded, 0);
    ensure!(r.take(4)? == b"MRS\x01", "not an MRSv1 rule set");
    let behavior = r.byte()?;
    let _count = r.u64()?;
    let extra = r.length(1)?;
    r.take(extra)?;
    ensure!(r.byte()? == 1, "unsupported MRS set version");
    let mut data = SetData::default();
    match behavior {
        0 => domains(&mut r, &mut data)?,
        1 => {
            for _ in 0..r.length(32)? {
                let from = address(r.take(16)?);
                let to = address(r.take(16)?);
                ensure!(from.is_ipv4() == to.is_ipv4() && from <= to, "invalid MRS address range");
                data.ip_ranges.push((from, to));
            }
        }
        2 => bail!("classical MRS rule sets are not defined by mihomo"),
        other => bail!("unknown MRS behavior {other}"),
    }
    ensure!(r.1 == r.0.len(), "trailing data in MRS rule set");
    Ok(data)
}

fn address(bytes: &[u8]) -> IpAddr {
    let v6 = Ipv6Addr::from(<[u8; 16]>::try_from(bytes).expect("16 bytes"));
    v6.to_ipv4_mapped().map_or(IpAddr::V6(v6), IpAddr::V4)
}

fn bit(words: &[u64], index: usize) -> bool {
    words.get(index / 64).is_some_and(|word| word >> (index % 64) & 1 == 1)
}

/// Rebuilds every key of the trie. Node 0 is the root; nodes are numbered in level
/// order, so the n-th label (a zero bit) leads to node n + 1, and a one bit ends a
/// node's labels.
fn domains(r: &mut Reader, data: &mut SetData) -> Result<()> {
    let words = |r: &mut Reader| -> Result<Vec<u64>> {
        let n = r.length(8)?;
        ensure!(n >= 1, "invalid MRS length");
        (0..n).map(|_| r.u64()).collect()
    };
    let leaves = words(r)?;
    let bitmap = words(r)?;
    let labels_len = r.length(1)?;
    ensure!(labels_len >= 1, "invalid MRS length");
    let labels = r.take(labels_len)?.to_vec();
    // One parent per edge, rather than a copy of every prefix (quadratic for a
    // single long branch). Materialize only leaves, with explicit expansion limits.
    let mut parents = vec![0usize];
    let (mut node, mut label) = (0usize, 0usize);
    for index in 0..bitmap.len() * 64 {
        if node >= parents.len() {
            break;
        }
        if bit(&bitmap, index) {
            node += 1;
            continue;
        }
        ensure!(label < labels.len(), "MRS labels do not match their bitmap");
        parents.push(node);
        label += 1;
    }
    ensure!(label == labels.len() && node == parents.len(), "MRS labels do not match their bitmap");
    ensure!(leaves.len() * 64 >= parents.len(), "truncated MRS leaves");
    let mut expanded = 0u64;
    for node in 1..parents.len() {
        if !bit(&leaves, node) {
            continue;
        }
        let mut key = Vec::new();
        let mut current = node;
        while current != 0 {
            ensure!(key.len() < 1024, "MRS domain name too long");
            key.push(labels[current - 1]);
            current = parents[current];
        }
        expanded += key.len() as u64;
        ensure!(expanded <= LIMIT, "MRS expanded domains exceed size limit");
        key.reverse();
        let key = String::from_utf8(key).map_err(|_| anyhow!("MRS domain is not UTF-8"))?;
        let domain: String = key.chars().rev().collect();
        add(data, &domain.to_ascii_lowercase())?;
    }
    Ok(())
}

fn add(data: &mut SetData, domain: &str) -> Result<()> {
    let pattern =
        |domain: &str| domain.split('.').map(|label| if label == "*" { "[^.]+".into() } else { regex::escape(label) }).collect::<Vec<String>>().join("\\.");
    if let Some(rest) = domain.strip_prefix("+.") {
        // `+.example.com` alone matches only names below it; mihomo stores the
        // apex as its own key when the rule included it, so that arrives separately.
        if rest.split('.').any(|label| label == "*") {
            // `+.*.example.com`: any depth of names below the single-label wildcard.
            data.regex.push(regex::Regex::new(&format!("^.+\\.{}$", pattern(rest)))?);
        } else {
            data.below.insert(rest.to_string());
        }
    } else if domain.split('.').any(|label| label == "*") {
        data.regex.push(regex::Regex::new(&format!("^{}$", pattern(domain)))?);
    } else if !domain.is_empty() {
        data.exact.insert(domain.to_string());
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Builds a domain set the way mihomo does (sorted reversed keys, level order).
    pub(crate) fn domain_set(domains: &[&str]) -> Vec<u8> {
        let mut keys: Vec<Vec<u8>> = Vec::new();
        for domain in domains {
            let reversed = |s: &str| s.chars().rev().collect::<String>().into_bytes();
            // `!+.x` is the bare `+.x` key, as mihomo writes it for a `.x` (subdomains only) rule.
            if let Some(bare) = domain.strip_prefix('!') {
                keys.push(reversed(bare));
                continue;
            }
            if let Some(rest) = domain.strip_prefix("+.") {
                keys.push(reversed(rest));
            }
            keys.push(reversed(domain));
        }
        keys.sort();
        keys.dedup();
        let (mut leaves, mut bitmap, mut labels) = (Vec::<u64>::new(), Vec::<u64>::new(), Vec::new());
        let set = |words: &mut Vec<u64>, index: usize| {
            while words.len() <= index / 64 {
                words.push(0);
            }
            words[index / 64] |= 1 << (index % 64);
        };
        let (mut node, mut l) = (0, 0);
        let mut queue = vec![(0usize, keys.len())];
        for col in 0.. {
            if queue.is_empty() {
                break;
            }
            let mut next = Vec::new();
            for (mut start, end) in queue {
                if col == keys[start].len() {
                    set(&mut leaves, node);
                    start += 1;
                }
                let mut j = start;
                while j < end {
                    let from = j;
                    while j < end && keys[j][col] == keys[from][col] {
                        j += 1;
                    }
                    next.push((from, j));
                    labels.push(keys[from][col]);
                    while bitmap.len() <= l / 64 {
                        bitmap.push(0);
                    }
                    l += 1;
                }
                set(&mut bitmap, l);
                l += 1;
                node += 1;
            }
            queue = next;
        }
        while leaves.len() < bitmap.len() {
            leaves.push(0);
        }
        let mut out = b"MRS\x01\x00".to_vec();
        out.extend((domains.len() as u64).to_be_bytes());
        out.extend(0u64.to_be_bytes());
        out.push(1);
        for words in [&leaves, &bitmap] {
            out.extend((words.len() as u64).to_be_bytes());
            for word in words {
                out.extend(word.to_be_bytes());
            }
        }
        out.extend((labels.len() as u64).to_be_bytes());
        out.extend(labels);
        ruzstd::encoding::compress_to_vec(out.as_slice(), ruzstd::encoding::CompressionLevel::Fastest)
    }

    #[test]
    fn domain_sets_keep_exact_suffix_and_single_label_wildcards() {
        let data = parse(&domain_set(&["+.google.com", "exact.example", "*.one.example", "例子.测试"])).unwrap();
        assert!(data.below.contains("google.com"));
        assert!(data.exact.contains("exact.example") && data.exact.contains("例子.测试"));
        assert!(data.exact.contains("google.com"), "the apex mihomo stores for +. is kept");
        assert!(data.match_domain("google.com") && data.match_domain("www.google.com"));
        assert!(data.regex[0].is_match("a.one.example") && !data.regex[0].is_match("a.b.one.example"));
    }

    #[test]
    fn a_bare_suffix_key_matches_only_names_below_it() {
        let data = parse(&domain_set(&["!+.example.com"])).unwrap();
        assert!(data.match_domain("www.example.com") && data.match_domain("a.b.example.com"));
        assert!(!data.match_domain("example.com"), "the apex is a separate key in mihomo");
        assert!(!data.match_domain("badexample.com"));
        let wild = parse(&domain_set(&["!+.*.example.com", "*.example.com"])).unwrap();
        assert!(wild.match_domain("a.example.com"), "the single-label key");
        assert!(wild.match_domain("a.b.example.com") && wild.match_domain("x.a.b.example.com"), "any depth below the wildcard");
        assert!(!wild.match_domain("example.com") && !wild.match_domain("a.example.org"));
    }

    #[test]
    fn long_branches_and_incomplete_tries_are_rejected_without_prefix_expansion() {
        assert!(parse(&domain_set(&[&"a".repeat(1025)])).err().unwrap().to_string().contains("too long"));
        assert!(parse(&domain_set(&["EXAMPLE.COM"])).unwrap().match_domain("example.com"));
        let encoded = domain_set(&["example.com"]);
        let mut decoded = Vec::new();
        ruzstd::decoding::StreamingDecoder::new(encoded.as_slice()).unwrap().read_to_end(&mut decoded).unwrap();
        decoded.push(0);
        assert!(parse(&ruzstd::encoding::compress_to_vec(decoded.as_slice(), ruzstd::encoding::CompressionLevel::Fastest)).is_err());
        // Header + version + leaf vector length + one leaf word: the next u64 is bitmap length.
        let bitmap_len_at = 4 + 1 + 8 + 8 + 1 + 8 + 8;
        let words = u64::from_be_bytes(decoded[bitmap_len_at..bitmap_len_at + 8].try_into().unwrap()) as usize;
        let last_word = bitmap_len_at + 8 + (words - 1) * 8;
        decoded[last_word..last_word + 8].fill(0);
        decoded.pop();
        assert!(parse(&ruzstd::encoding::compress_to_vec(decoded.as_slice(), ruzstd::encoding::CompressionLevel::Fastest)).is_err());
    }

    #[test]
    fn ip_sets_are_address_ranges_and_damaged_files_are_refused() {
        let mut body = b"MRS\x01\x01".to_vec();
        body.extend(2u64.to_be_bytes());
        body.extend(0u64.to_be_bytes());
        body.push(1);
        body.extend(2u64.to_be_bytes());
        for (from, to) in [("10.0.0.0", "10.255.255.255"), ("2001:db8::", "2001:db8::ffff")] {
            for ip in [from, to] {
                let ip: IpAddr = ip.parse().unwrap();
                body.extend(match ip {
                    IpAddr::V4(v4) => v4.to_ipv6_mapped().octets(),
                    IpAddr::V6(v6) => v6.octets(),
                });
            }
        }
        let data = parse(&ruzstd::encoding::compress_to_vec(body.as_slice(), ruzstd::encoding::CompressionLevel::Fastest)).unwrap();
        assert_eq!(data.ip_ranges[0], ("10.0.0.0".parse().unwrap(), "10.255.255.255".parse().unwrap()));
        assert!(data.ip_ranges[1].0.is_ipv6());
        let truncated = &body[..body.len() - 8];
        assert!(parse(&ruzstd::encoding::compress_to_vec(truncated, ruzstd::encoding::CompressionLevel::Fastest)).is_err());
        assert!(parse(b"not zstd").is_err());
    }
}
