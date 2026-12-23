//! `[Proxy]` lines as Surge writes them. Subscriptions carry its spelling (`username` and
//! `password` without a name, `h2-connect`, `udp-relay`, `download-bandwidth`…); it is turned
//! into Sluice's own here, before a protocol reads its options, so each keeps one spelling.

use super::proxy::Options;
use super::*;
use std::borrow::Cow;

/// Options without which the node does not work or is not the one its owner chose. A
/// subscription's other unknown options are left off and reported; one of these skips the node.
///
/// `underlying-proxy` is not one: `subscription::dialers_of` makes a chain of it.
const REQUIRED: [&str; 5] = ["shadow-tls-password", "gecko-password", "encryption", "client-cert", "ech-config"];

/// Takes a comment off the end of a line: ` //` or a condition such as ` #!MACOS-ONLY`, outside
/// quotes. Surge also reads ` #` and ` ;`
/// so, but node and group names such as `HK #1` are common in the lines read here.
pub(crate) fn without_comment(line: &str) -> &str {
    let mut quoted = false;
    let mut previous = '\0';
    for (at, c) in line.char_indices() {
        if c == '"' && previous != '\\' {
            quoted = !quoted;
        } else if !quoted && previous.is_whitespace() && (line[at..].starts_with("//") || line[at..].starts_with("#!")) {
            return line[..at].trim_end();
        }
        previous = c;
    }
    line
}

/// `(node, the policy it is reached through)` of a line with `underlying-proxy`.
pub(crate) fn underlying_proxy(line: &str) -> Option<(String, String)> {
    let (name, rest) = split_kv(without_comment(line)).ok()?;
    let through =
        proxy::proxy_fields(rest).ok()?.into_iter().filter_map(|field| split_kv(field).ok()).find(|(key, _)| key.eq_ignore_ascii_case("underlying-proxy"))?;
    Some((name.to_string(), unquote(through.1).to_string()))
}

pub(super) fn kind(kind: &str) -> &str {
    if kind == "h2-connect" {
        "http2"
    } else {
        kind
    }
}

/// The fields after the port. For an HTTP or SOCKS5 proxy the first two may be the user name
/// and password alone.
pub(super) fn named_credentials<'a>(kind: &str, fields: &[&'a str]) -> Vec<Cow<'a, str>> {
    // Base64 padding is part of a password, not a name and a value.
    let bare = |field: &str| !field.trim_end_matches('=').contains('=');
    let upstream = matches!(kind, "http" | "https" | "http2" | "socks5" | "socks5-tls");
    let positional = if !upstream { 0 } else { fields.iter().take(2).take_while(|field| bare(field)).count() };
    fields
        .iter()
        .enumerate()
        .map(|(i, field)| match i {
            _ if i >= positional => Cow::Borrowed(*field),
            0 => Cow::Owned(format!("username={field}")),
            _ => Cow::Owned(format!("password={field}")),
        })
        .collect()
}

/// Renames Surge's options to Sluice's.
pub(super) fn translate(kind: &str, options: &mut Options) -> Result<()> {
    if matches!(kind, "tuic" | "tuic-v5") && options.has("token") && !options.has("uuid") {
        bail!("unsupported proxy parameter(s): token (TUIC v4; Sluice speaks v5, with uuid and password)");
    }
    // The ones that cannot carry UDP keep the word: unknown there, as before.
    if !matches!(kind, "http" | "https" | "http2" | "ssh") {
        options.rename("udp-relay", "udp");
    }
    if options.is("ws", ["true", "1"]) && options.is("ws-http-upgrade", ["true", "1"]) {
        options.take("ws");
        options.rename("ws-http-upgrade", "http-upgrade");
    } else {
        options.drop_if("ws-http-upgrade", &["false", "0"]);
    }
    // VMess headers are AEAD here unless `alter-id` says otherwise.
    options.drop_if("vmess-aead", &["true", "1"]);
    if kind == "anytls" {
        options.drop_if("reuse", &["true", "1"]);
    }
    if kind == "vless" {
        options.drop_if("encryption", &["none", ""]);
    }
    if matches!(kind, "hysteria2" | "hy2") {
        options.rename("download-bandwidth", "down");
        if options.has("salamander-password") && !options.has("obfs") {
            options.rename("salamander-password", "obfs-password");
            options.set("obfs", "salamander");
        }
    }
    match options.get("block-quic") {
        Some("on") => options.set("block-quic", "true"),
        Some("off") => options.set("block-quic", "false"),
        // Surge's own judgment of the node or of the client; Sluice blocks only when told to.
        Some("auto" | "adaptive") => {
            options.take("block-quic");
        }
        _ => {}
    }
    if options.get("client-fingerprint").is_some_and(|client| client.starts_with("chromium-")) {
        options.set("client-fingerprint", "chrome");
    }
    // Sluice separates a list with `|`, as a comma ends a field.
    if let Some(list) = options.get("alpn").filter(|list| list.contains(',')) {
        let list = list.split(',').map(str::trim).collect::<Vec<_>>().join("|");
        options.set("alpn", &list);
    }
    if options.get("sni") == Some("off") {
        match kind {
            "tuic" | "tuic-v5" => {
                options.take("sni");
                options.set("disable-sni", "true");
            }
            "trojan" | "vmess" | "vless" | "anytls" | "http" | "https" | "http2" | "socks5" | "socks5-tls" | "hysteria2" | "hy2"
                if !options.has("reality-public-key") => {}
            _ => bail!("unsupported proxy parameter(s): sni=off for this proxy type"),
        }
    }
    // Without verification the pinned certificate is the only check there is.
    if options.has("server-cert-fingerprint-sha256") && options.is("skip-cert-verify", ["true", "1"]) {
        bail!("unsupported proxy parameter(s): server-cert-fingerprint-sha256 with skip-cert-verify");
    }
    Ok(())
}

/// Refuses a subscription's node when an option nothing read is one it cannot do without.
pub(super) fn refuse_missing(left: &[String]) -> Result<()> {
    match left.iter().find(|key| REQUIRED.contains(&key.as_str())) {
        Some(key) => bail!("unsupported proxy parameter(s): {key}"),
        None => Ok(()),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::util::Target;
    use tokio::io::AsyncReadExt;

    const UUID: &str = "0233d11c-15a4-47d3-ade3-48ffca0ce119";

    /// The line as Sluice writes it back, and the options left off.
    fn read(line: &str) -> (String, Vec<String>) {
        let (name, def, ignored) = parse_subscription_proxy(line).unwrap_or_else(|e| panic!("{line}: {e:#}"));
        (def.to_line(&name), ignored)
    }

    #[test]
    fn surge_lines_become_the_same_node_in_sluices_words() {
        for (surge, sluice) in [
            ("A = http, h.example, 8080, user, pa==", "A = http, h.example, 8080, username=user, password=pa=="),
            ("A = https, h.example, 443, user, \"a,b\", sni=s.example", "A = https, h.example, 443, username=user, password=\"a,b\", sni=s.example"),
            (
                "A = socks5-tls, h.example, 443, user, pw, skip-cert-verify=true",
                "A = socks5-tls, h.example, 443, username=user, password=pw, skip-cert-verify=true",
            ),
            ("A = h2-connect, h.example, 443, username=u, password=p", "A = http2, h.example, 443, username=u, password=p"),
            ("A = ss, h.example, 1, encrypt-method=aes-128-gcm, password=p, udp-relay=true", "A = ss, h.example, 1, encrypt-method=aes-128-gcm, password=p"),
            (
                "A = ss, h.example, 1, encrypt-method=aes-128-gcm, password=p, udp-relay=false",
                "A = ss, h.example, 1, encrypt-method=aes-128-gcm, password=p, udp=false",
            ),
            (
                "A = trojan, h.example, 1, password=p, ws=true, ws-http-upgrade=true, ws-path=/x",
                "A = trojan, h.example, 1, password=p, http-upgrade=true, ws-path=/x",
            ),
            ("A = trojan, h.example, 1, password=p, block-quic=on", "A = trojan, h.example, 1, password=p, block-quic=true"),
            ("A = trojan, h.example, 1, password=p, block-quic=adaptive", "A = trojan, h.example, 1, password=p"),
            ("A = trojan, h.example, 1, password=p, alpn=\"h2,http/1.1\"", "A = trojan, h.example, 1, password=p, alpn=h2|http/1.1"),
            ("A = trojan, h.example, 1, password=p, client-fingerprint=chromium-155", "A = trojan, h.example, 1, password=p, client-fingerprint=chrome"),
            ("A = anytls, h.example, 1, password=p, reuse=true", "A = anytls, h.example, 1, password=p"),
            (
                "A = hysteria2, h.example, 1, password=p, download-bandwidth=100, salamander-password=s",
                "A = hysteria2, h.example, 1, password=p, down=100, obfs=salamander, obfs-password=s",
            ),
        ] {
            let (line, ignored) = read(surge);
            assert_eq!(line, read(sluice).0, "{surge}");
            assert!(ignored.is_empty(), "{surge}: {ignored:?}");
            // A profile's own line reads the same words.
            assert_eq!(parse_proxy(surge).unwrap().1.to_line("A"), line);
        }
        let vmess = format!("A = vmess, h.example, 1, username={UUID}, tls=true, vmess-aead=true");
        assert!(read(&vmess).1.is_empty());
        let (tuic, _) = read(&format!("A = tuic-v5, h.example, 1, uuid={UUID}, password=p, sni=off"));
        assert!(tuic.contains("disable-sni=true") && !tuic.contains("sni=off"), "{tuic}");
    }

    #[test]
    fn a_node_is_refused_when_what_it_needs_is_not_supported() {
        for (line, option) in [
            ("A = tuic, h.example, 1, token=t".to_string(), "token"),
            ("A = hysteria2, h.example, 1, password=p, gecko-password=g".into(), "gecko-password"),
            (format!("A = vless, h.example, 1, username={UUID}, encryption=mlkem768x25519plus.native"), "encryption"),
            ("A = trojan, h.example, 1, password=p, shadow-tls-password=s".into(), "shadow-tls-password"),
            ("A = trojan, h.example, 1, password=p, skip-cert-verify=true, server-cert-fingerprint-sha256=00".into(), "server-cert-fingerprint-sha256"),
            ("A = wireguard, section-name=home".into(), "section-name"),
        ] {
            let error = format!("{:#}", parse_subscription_proxy(&line).unwrap_err());
            assert_eq!(crate::subscription::key_from_error(&error), format!("node-option:{option}"), "{line}: {error}");
        }
        // Tuning and testing options only cost what they tune: the node stays and says so.
        let (_, ignored) = read("A = trojan, h.example, 1, password=p, tfo=true, test-url=http://t.example, ecn=true");
        assert_eq!(ignored, ["ecn", "test-url", "tfo"]);
        assert!(parse_proxy("A = trojan, h.example, 1, password=p, ecn=true").is_err(), "in a profile an unknown option is a mistake");
    }

    #[test]
    fn a_comment_ends_a_line_only_outside_quotes_and_after_a_space() {
        assert_eq!(without_comment("A = ss, h, 1, password=p // note"), "A = ss, h, 1, password=p");
        assert_eq!(without_comment("DOMAIN,a.test,REJECT #!MACOS-ONLY"), "DOMAIN,a.test,REJECT");
        for whole in ["A = trojan, h, 1, password=\"a // b\"", "A = ss, h, 1, test-url=http://a.example/", "HK #1 = ss, h, 1, password=p"] {
            assert_eq!(without_comment(whole), whole);
        }
    }

    /// The first bytes a node sends, before any answer.
    async fn first_bytes(line: &str) -> Vec<u8> {
        let (name, def) = parse_proxy(line).unwrap();
        let outbound = crate::router::build_outbound(&name, &def).unwrap();
        let (raw, mut peer) = tokio::io::duplex(65536);
        let target = Target::new("example.test", 443);
        let mut bytes = vec![0; 16384];
        let connect = crate::transport::through(Box::new(raw), async {
            match &outbound {
                crate::router::Outbound::Snell(node) => node.connect(&target).await.map(|_| ()),
                crate::router::Outbound::Trojan(node) => node.connect(&target).await.map(|_| ()),
                _ => unreachable!(),
            }
        });
        let count = tokio::select! { count = peer.read(&mut bytes) => count.unwrap(), result = connect => panic!("{result:?}") };
        bytes.truncate(count);
        bytes
    }

    fn holds(bytes: &[u8], text: &str) -> bool {
        bytes.windows(text.len()).any(|window| window == text.as_bytes())
    }

    #[tokio::test]
    async fn snell_starts_with_the_shadow_tls_handshake() {
        let line = "A = snell, h.example, 443, psk=p, version=4, reuse=true, shadow-tls-password=s, shadow-tls-sni=www.apple.com, shadow-tls-version=3";
        let hello = first_bytes(line).await;
        assert_eq!(hello[..2], [0x16, 0x03], "a TLS handshake record");
        assert!(holds(&hello, "www.apple.com"));
        assert_eq!(read(&read(line).0).0, read(line).0, "written back whole");
        assert!(parse_proxy("A = snell, h.example, 1, psk=p, version=4, shadow-tls-password=s, shadow-tls-sni=a.com, obfs=http").is_err());
    }

    #[tokio::test]
    async fn sni_off_sends_no_server_name() {
        let named = first_bytes("A = trojan, h.example, 443, password=p").await;
        assert!(holds(&named, "h.example"));
        for line in ["A = trojan, h.example, 443, password=p, sni=off", "A = trojan, h.example, 443, password=p, sni=off, client-fingerprint=chrome"] {
            let bare = first_bytes(line).await;
            // The server-name extension (type 0, a list, one host name) holding `off` or the host.
            assert!(bare[0] == 0x16 && !holds(&bare, "h.example") && !holds(&bare, "\0\0\x03off"), "{line}");
        }
    }
}
