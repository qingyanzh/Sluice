//! The certificate authority that signs the leaf certificates decryption answers with.

use super::*;

/// Where `sluice mitm gen-ca` keeps its CA:
/// `~/Library/Application Support/Sluice` of the profile's owner (see
/// [`crate::resource_cache::user_home`]): the same folder for the user's core and the
/// helper's root core, which has no `HOME`.
pub fn default_dir() -> Result<PathBuf> {
    Ok(crate::resource_cache::user_home().context("find the home folder for the MITM CA")?.join("Library/Application Support/Sluice"))
}

pub(super) fn expand(p: &str) -> Result<PathBuf> {
    crate::resource_cache::profile_path(p).with_context(|| format!("resolve MITM path {p}"))
}

pub struct Ca {
    pub(super) cert_der: CertificateDer<'static>,
    issuer: rcgen::Certificate,
    key: KeyPair,
}

impl Ca {
    /// A new self-signed CA: `(cert_pem, key_pem)`.
    pub fn generate() -> Result<(String, String)> {
        let key = KeyPair::generate_for(&rcgen::PKCS_ECDSA_P256_SHA256)?;
        let mut p = CertificateParams::default();
        let mut dn = DistinguishedName::new();
        let tag = hex::encode(rand::random::<[u8; 3]>()).to_uppercase();
        dn.push(DnType::CommonName, format!("Sluice MITM CA {tag}"));
        dn.push(DnType::OrganizationName, "Sluice");
        p.distinguished_name = dn;
        p.is_ca = IsCa::Ca(BasicConstraints::Constrained(0));
        p.key_usages = vec![KeyUsagePurpose::KeyCertSign, KeyUsagePurpose::CrlSign, KeyUsagePurpose::DigitalSignature];
        let now = time::OffsetDateTime::now_utc();
        p.not_before = now - time::Duration::days(1);
        p.not_after = now + time::Duration::days(3650);
        let cert = p.self_signed(&key)?;
        Ok((cert.pem(), key.serialize_pem()))
    }

    fn from_parts(cert_der: CertificateDer<'static>, key: KeyPair) -> Result<Self> {
        let params = CertificateParams::from_ca_cert_der(&cert_der).context("parse CA certificate")?;
        // Re-signed only to serve as the issuer: subject and key are what leaves refer to.
        let issuer = params.self_signed(&key)?;
        Ok(Ca { cert_der, issuer, key })
    }

    pub fn from_pem(cert_pem: &str, key_pem: &str) -> Result<Self> {
        let der = pem_block(cert_pem, "CERTIFICATE")?;
        Self::from_parts(CertificateDer::from(der), KeyPair::from_pem(key_pem).context("parse CA key")?)
    }

    pub fn from_p12(data: &[u8], pass: &str) -> Result<Self> {
        let ks = p12_keystore::KeyStore::from_pkcs12(data, pass).map_err(|e| anyhow!("read PKCS#12: {e}"))?;
        let chain = ks
            .entries()
            .find_map(|(_, e)| match e {
                p12_keystore::KeyStoreEntry::PrivateKeyChain(c) => Some(c.clone()),
                _ => None,
            })
            .ok_or_else(|| anyhow!("PKCS#12 has no private key"))?;
        let cert = chain.chain().first().ok_or_else(|| anyhow!("PKCS#12 has no certificate"))?;
        let key = KeyPair::try_from(chain.key()).context("parse PKCS#12 key")?;
        Self::from_parts(CertificateDer::from(cert.as_der().to_vec()), key)
    }

    pub fn load(cfg: &MitmConfig) -> Result<Self> {
        if let Some(p12) = &cfg.ca_p12 {
            let path = expand(p12)?;
            let data = if path.is_file() { std::fs::read(&path)? } else { p12.as_bytes().to_vec() };
            let text = String::from_utf8_lossy(&data);
            let compact: String = text.chars().filter(|c| !c.is_whitespace()).collect();
            let der = base64::engine::general_purpose::STANDARD.decode(&compact).unwrap_or(data);
            return Self::from_p12(&der, cfg.ca_passphrase.as_deref().unwrap_or("")).context("ca-p12");
        }
        let dir = default_dir()?;
        let cert = match cfg.ca_cert.as_deref() {
            Some(p) => expand(p)?,
            None => dir.join("ca.crt"),
        };
        let key = match cfg.ca_key.as_deref() {
            Some(p) => expand(p)?,
            None => dir.join("ca.key"),
        };
        let read = |p: &Path| {
            std::fs::read_to_string(p).with_context(|| format!("read MITM CA {} (create one with `sluice mitm gen-ca`, or set ca-p12)", p.display()))
        };
        if let Some(problem) = key_exposure(&key) {
            log::warn!("MITM CA: {problem}");
        }
        Self::from_pem(&read(&cert)?, &read(&key)?)
    }

    /// A leaf for `host` signed by this CA, carrying `key`'s public key.
    pub fn leaf(&self, host: &str, key: &KeyPair) -> Result<CertificateDer<'static>> {
        let mut p = CertificateParams::default();
        let mut dn = DistinguishedName::new();
        dn.push(DnType::CommonName, host);
        p.distinguished_name = dn;
        p.subject_alt_names = vec![match host.parse::<std::net::IpAddr>() {
            Ok(ip) => SanType::IpAddress(ip),
            Err(_) => SanType::DnsName(host.try_into()?),
        }];
        p.extended_key_usages = vec![ExtendedKeyUsagePurpose::ServerAuth];
        p.key_usages = vec![KeyUsagePurpose::DigitalSignature, KeyUsagePurpose::KeyEncipherment];
        p.use_authority_key_identifier_extension = true;
        let now = time::OffsetDateTime::now_utc();
        p.not_before = now - time::Duration::days(1);
        // Apple rejects TLS leaves valid for more than 398 days.
        p.not_after = now + time::Duration::days(365);
        p.serial_number = Some(rcgen::SerialNumber::from_slice(&rand::random::<[u8; 16]>()[..]));
        Ok(p.signed_by(key, &self.issuer, &self.key)?.der().clone())
    }
}

pub(super) fn pem_block(pem: &str, label: &str) -> Result<Vec<u8>> {
    let begin = format!("-----BEGIN {label}-----");
    let end = format!("-----END {label}-----");
    let start = pem.find(&begin).ok_or_else(|| anyhow!("no {label} in PEM"))? + begin.len();
    let stop = pem[start..].find(&end).ok_or_else(|| anyhow!("unterminated {label} PEM"))? + start;
    let b64: String = pem[start..stop].chars().filter(|c| !c.is_whitespace()).collect();
    Ok(base64::engine::general_purpose::STANDARD.decode(b64)?)
}

/// `sluice mitm gen-ca`: writes `ca.crt` / `ca.key` to [`default_dir`] and prints how to trust it.
pub fn gen_ca(force: bool) -> Result<()> {
    let dir = default_dir()?;
    let (crt, key) = (dir.join("ca.crt"), dir.join("ca.key"));
    if crt.exists() && !force {
        bail!("{} already exists (pass --force to replace it)", crt.display());
    }
    std::fs::create_dir_all(&dir)?;
    let (cert_pem, key_pem) = Ca::generate()?;
    write_ca(&dir, &cert_pem, &key_pem)?;
    println!("wrote {} and {}", crt.display(), key.display());
    println!("Sluice does not install it. To trust it for HTTPS decryption, run:");
    println!("  sudo security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain \"{}\"", crt.display());
    println!("then list the hosts to decrypt under [MITM] hostname = ...");
    Ok(())
}

/// Writes a new CA pair into `dir` as `ca.key` (owner-only) and `ca.crt`. Both are written to
/// fresh files first and renamed into place, key first: a failure leaves the old pair whole, an
/// old key file's looser permissions are not inherited, and a link planted at either name is
/// replaced rather than followed.
fn write_ca(dir: &Path, cert_pem: &str, key_pem: &str) -> Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let stage = |name: &str, body: &str, mode: u32| -> Result<std::path::PathBuf> {
        let path = dir.join(format!(".{name}.{}.{:08x}", std::process::id(), rand::random::<u32>()));
        let mut f = std::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .mode(mode)
            .custom_flags(libc::O_NOFOLLOW)
            .open(&path)
            .with_context(|| format!("create {}", path.display()))?;
        f.write_all(body.as_bytes())?;
        f.sync_all()?;
        Ok(path)
    };
    let key = stage("ca.key", key_pem, 0o600)?;
    let cert = match stage("ca.crt", cert_pem, 0o644) {
        Ok(cert) => cert,
        Err(e) => {
            let _ = std::fs::remove_file(&key);
            return Err(e);
        }
    };
    if let Err(e) = std::fs::rename(&key, dir.join("ca.key")) {
        let _ = std::fs::remove_file(&key);
        let _ = std::fs::remove_file(&cert);
        return Err(e.into());
    }
    std::fs::rename(&cert, dir.join("ca.crt"))?;
    Ok(())
}

/// Why a CA key file is exposed, if it is: readable by its group or by everyone.
pub(super) fn key_exposure(path: &Path) -> Option<String> {
    use std::os::unix::fs::PermissionsExt;
    let mode = std::fs::metadata(path).ok()?.permissions().mode() & 0o777;
    (mode & 0o077 != 0).then(|| format!("{} is readable by other users (mode {mode:o}); run chmod 600 on it", path.display()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mitm::tests::{cfg, test_ca};

    /// A replaced CA key is owner-only even when the old file was not, a link planted at
    /// either name is replaced instead of written through, and the pair loads.
    #[test]
    fn a_new_ca_is_written_owner_only_without_following_links() {
        use std::os::unix::fs::PermissionsExt;
        let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-ca-{}", rand::random::<u64>())));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("ca.key"), "old").unwrap();
        std::fs::set_permissions(dir.join("ca.key"), std::fs::Permissions::from_mode(0o644)).unwrap();
        let outside = dir.join("outside.txt");
        std::fs::write(&outside, "untouched").unwrap();
        std::os::unix::fs::symlink(&outside, dir.join("ca.crt")).unwrap();
        assert!(key_exposure(&dir.join("ca.key")).is_some(), "a 644 key is reported");
        let (cert, key) = Ca::generate().unwrap();
        write_ca(&dir, &cert, &key).unwrap();
        assert_eq!(std::fs::metadata(dir.join("ca.key")).unwrap().permissions().mode() & 0o777, 0o600);
        assert!(key_exposure(&dir.join("ca.key")).is_none());
        assert!(!std::fs::symlink_metadata(dir.join("ca.crt")).unwrap().file_type().is_symlink());
        assert_eq!(std::fs::read_to_string(&outside).unwrap(), "untouched");
        Ca::from_pem(&std::fs::read_to_string(dir.join("ca.crt")).unwrap(), &std::fs::read_to_string(dir.join("ca.key")).unwrap()).unwrap();
        assert!(std::fs::read_dir(&dir).unwrap().all(|e| !e.unwrap().file_name().to_string_lossy().starts_with('.')), "no staging files left");
    }

    #[test]
    fn leaf_chains_to_ca() {
        let m = Mitm::with_ca(&cfg("*"), test_ca()).unwrap();
        let a = m.server_config("a.test").unwrap();
        assert!(Arc::ptr_eq(&a, &m.server_config("a.test").unwrap()));
        assert_eq!(a.alpn_protocols[0], b"h2");
        m.ca.leaf("127.0.0.1", &m.leaf_key).unwrap();
    }

    #[test]
    fn p12_ca() {
        // A PKCS#12 bundle of a freshly generated CA, written by p12-keystore itself.
        let (c, k) = Ca::generate().unwrap();
        let key = KeyPair::from_pem(&k).unwrap();
        let cert = p12_keystore::Certificate::from_der(&pem_block(&c, "CERTIFICATE").unwrap()).unwrap();
        let mut ks = p12_keystore::KeyStore::new();
        ks.add_entry("ca", p12_keystore::KeyStoreEntry::PrivateKeyChain(p12_keystore::PrivateKeyChain::new(key.serialize_der(), [1u8; 20], [cert])));
        let der = ks.writer("pw").write().unwrap();
        let b64 = base64::engine::general_purpose::STANDARD.encode(&der);
        let mut mc = cfg("*");
        mc.ca_p12 = Some(b64);
        mc.ca_passphrase = Some("pw".into());
        let ca = Ca::load(&mc).unwrap();
        ca.leaf("x.test", &key).unwrap();
        mc.ca_passphrase = Some("wrong".into());
        assert!(Ca::load(&mc).is_err());
    }
}
