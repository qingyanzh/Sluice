//! Account keys, verification codes and session tokens.
//!
//! - Account keys: `SLC-XXXX-XXXX-XXXX-XXXX`, 16 Crockford base32 symbols (80 bits), hashed
//!   with argon2id and a per-key salt. Only the hash and the last four symbols are stored.
//! - Codes and tokens: random, stored as HMAC-SHA256 under the server secret, so a leaked
//!   database alone cannot be used to sign in.

use argon2::password_hash::{rand_core::OsRng, PasswordHash, PasswordHasher, PasswordVerifier, SaltString};
use argon2::Argon2;
use base64::Engine;
use hmac::{Hmac, Mac};
use rand::{Rng, RngCore};
use sha2::Sha256;
use subtle::ConstantTimeEq;

const ALPHABET: &[u8; 32] = b"0123456789ABCDEFGHJKMNPQRSTVWXYZ";

/// A new account key, as shown to the user once.
pub fn new_key() -> String {
    let mut rng = rand::thread_rng();
    let symbols: String = (0..16).map(|_| ALPHABET[rng.gen_range(0..32)] as char).collect();
    format!("SLC-{}-{}-{}-{}", &symbols[0..4], &symbols[4..8], &symbols[8..12], &symbols[12..16])
}

/// The 16 key symbols, forgiving case, separators and look-alike letters; `None` if the
/// input is not a key.
pub fn normalize_key(input: &str) -> Option<String> {
    let mut s: String = input.chars().filter(|c| c.is_ascii_alphanumeric()).map(|c| c.to_ascii_uppercase()).collect();
    if s.len() == 19 && s.starts_with("SLC") {
        s.drain(..3);
    }
    let s: String = s
        .chars()
        .map(|c| match c {
            'O' => '0',
            'I' | 'L' => '1',
            c => c,
        })
        .collect();
    (s.len() == 16 && s.bytes().all(|b| ALPHABET.contains(&b))).then_some(s)
}

pub fn hash_key(normalized: &str) -> String {
    let salt = SaltString::generate(&mut OsRng);
    Argon2::default().hash_password(normalized.as_bytes(), &salt).expect("argon2 hash").to_string()
}

pub fn verify_key(normalized: &str, phc: &str) -> bool {
    PasswordHash::new(phc).is_ok_and(|hash| Argon2::default().verify_password(normalized.as_bytes(), &hash).is_ok())
}

/// A hash to verify against when the email is unknown, so both answers take as long.
pub fn dummy_key_hash() -> &'static str {
    use std::sync::OnceLock;
    static HASH: OnceLock<String> = OnceLock::new();
    HASH.get_or_init(|| hash_key("0000000000000000"))
}

/// A six-digit verification code.
pub fn new_code() -> String {
    format!("{:06}", rand::thread_rng().gen_range(0..1_000_000))
}

/// A 256-bit session or device token, base64url.
pub fn new_token() -> String {
    let mut bytes = [0u8; 32];
    rand::thread_rng().fill_bytes(&mut bytes);
    base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(bytes)
}

/// HMAC-SHA256 of the parts under the server secret, hex.
pub fn mac(secret: &[u8], parts: &[&str]) -> String {
    let mut m = <Hmac<Sha256> as Mac>::new_from_slice(secret).expect("hmac key");
    for part in parts {
        m.update(part.as_bytes());
        m.update(&[0]);
    }
    m.finalize().into_bytes().iter().map(|b| format!("{b:02x}")).collect()
}

pub fn equal(a: &str, b: &str) -> bool {
    a.len() == b.len() && bool::from(a.as_bytes().ct_eq(b.as_bytes()))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn keys_are_forgiving_but_strict_about_length_and_alphabet() {
        let key = new_key();
        let normal = normalize_key(&key).unwrap();
        assert_eq!(normal.len(), 16);
        assert_eq!(normalize_key(&key.to_lowercase().replace('-', " ")), Some(normal.clone()));
        assert_eq!(normalize_key("slc-aqnx-kdon-vvqo-rvt2").as_deref(), Some("AQNXKD0NVVQ0RVT2"));
        assert_eq!(normalize_key("SLC-ILIL-0000-0000-0000").as_deref(), Some("1111000000000000"));
        assert!(normalize_key("SLC-AAAA-BBBB-CCCC").is_none());
        assert!(normalize_key("SLC-UUUU-BBBB-CCCC-DDDD").is_none());
        let hash = hash_key(&normal);
        assert!(verify_key(&normal, &hash));
        assert!(!verify_key("0000000000000000", &hash));
    }

    #[test]
    fn codes_and_tokens_have_the_right_shape() {
        assert!(new_code().len() == 6 && new_code().bytes().all(|b| b.is_ascii_digit()));
        assert_eq!(new_token().len(), 43);
        assert_ne!(mac(b"k", &["a", "bc"]), mac(b"k", &["ab", "c"]));
        assert!(equal("abc", "abc") && !equal("abc", "abd") && !equal("abc", "ab"));
    }
}
