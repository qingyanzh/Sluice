use super::*;

#[test]
fn capture_drains_output_larger_than_a_pipe() {
    let out = capture("/bin/sh", &["-c", "head -c 200000 /dev/zero | tr '\\0' x"], Duration::from_secs(10));
    assert!(out.contains("exit: exit status: 0"), "{}", &out[..out.len().min(200)]);
    assert!(out.matches('x').count() >= 200_000);
}

#[test]
fn passwords_header_rewrites_and_path_tokens_are_masked() {
    let out = redact("A = trojan, a.example, 443, password=[whole-secret], sni=x\nB = trojan, b.example, 443, password=a&exposed-secret\nC = ss, c.example, 1, password=two words\n");
    assert!(!out.contains("whole-secret") && !out.contains("exposed-secret") && !out.contains("two words"), "{out}");
    assert!(out.contains("sni=x"), "the next option is kept: {out}");
    let out = redact(
        "http-request ^https://api.example.com/ header-add Authorization \"Bearer rewrite-secret\"\nhttp-request ^https://x/ header-replace Cookie sid=abc\n",
    );
    assert!(!out.contains("rewrite-secret") && !out.contains("sid=abc"), "{out}");
    let out = redact("A = policy-path=https://sub.example.com/link/AbCdEfGhIjKlMnOp\n");
    assert!(!out.contains("AbCdEfGhIjKlMnOp"), "{out}");
    assert!(redact("https://dns.example/dns-query").ends_with("/dns-query"));
}

#[test]
fn closed_output_uses_panic_payload_and_preserves_other_failures() {
    let message = "failed printing to stdout: Broken pipe (os error 32)".to_string();
    assert!(is_closed_output(&message));
    assert!(is_closed_output(&"failed printing to stderr: Broken pipe (os error 32)"));
    assert!(!is_closed_output(&"failed printing to stdout: No space left on device (os error 28)"));
    assert!(is_closed_output(&"failed printing to stdout: Bad file descriptor (os error 9)"), "an orphaned core whose stdout was closed");
    assert!(is_closed_output(&"failed printing to stderr: Input/output error (os error 5)"));
    assert!(!is_closed_output(&"unexpected failure: Broken pipe (os error 32)"));
    assert!(!is_closed_output(&42));
}

const UUID: &str = "b831381d-6324-4d53-ad4f-8cda48b30811";

fn assert_clean(out: &str, secrets: &[&str]) {
    for s in secrets {
        assert!(!out.contains(s), "{s:?} leaked in:\n{out}");
    }
}

#[test]
fn proxy_lines_every_type() {
    let cfg = format!(
        "[Proxy]\n\
             SS = ss, 1.2.3.4, 8388, encrypt-method=aes-256-gcm, password=ss-pass-1\n\
             TJ = trojan, t.example.com, 443, password=tj-pass-2, sni=t.example.com, skip-cert-verify=true\n\
             VM = vmess, v.example.com, 443, username={UUID}, encrypt-method=auto, tls=true, ws=true, ws-path=/ray, ws-headers=Host:v.example.com|Authorization:Bearer tok-3\n\
             VL = vless, l.example.com, 443, uuid={UUID}, sni=www.apple.com, reality-public-key=PubKeyXyz123, reality-short-id=0123abcd, flow=xtls-rprx-vision\n\
             HY = hysteria2, h.example.com, 443, password=hy-pass-4, obfs=salamander, obfs-password=obfs-secret-5, port-hopping=443;20000-50000\n"
    );
    let out = redact(&cfg);
    assert_clean(
        &out,
        &[
            "ss-pass-1",
            "tj-pass-2",
            UUID,
            "tok-3",
            "PubKeyXyz123",
            "0123abcd",
            "hy-pass-4",
            "obfs-secret-5",
            "1.2.3.4",
            "t.example.com",
            "v.example.com",
            "l.example.com",
            "h.example.com",
        ],
    );
    // Non-secret structure survives for debugging.
    for keep in ["encrypt-method=aes-256-gcm", "skip-cert-verify=true", "ws-path=/ray", "flow=xtls-rprx-vision", "port-hopping=443;20000-50000"] {
        assert!(out.contains(keep), "{keep:?} lost in:\n{out}");
    }
}

#[test]
fn one_host_masks_to_one_placeholder_in_every_layer() {
    // The shape the VM showed: the URL, then the error chain naming the server bare.
    let shape = "subscription \"Gamma\": download failed: download http://203.0.113.9:1/sub/token: connect download server: tcp connect error to 203.0.113.9:1";
    let out = redact(shape);
    let masked = private_host("203.0.113.9");
    assert_eq!(out.matches(&masked).count(), 2, "{out}");
    assert!(!out.contains("203.0.113.9"), "{out}");
    // This Mac's own address stays readable, the same in the URL and the text.
    let local = redact("download http://127.0.0.1:1/sub: connect download server: tcp connect error to 127.0.0.1:1");
    assert!(local.contains("http://127.0.0.1:1/") && local.contains("to 127.0.0.1:1"), "{local}");
    assert!(!local.contains("host-"), "{local}");
    assert!(local.contains("tcp connect error"), "the core's words are not a server name: {local}");
    // A YAML or JSON server field still is.
    assert!(!redact("proxies:\n  - name: a\n    server: node.example.org\n").contains("node.example.org"));
    assert!(!redact(r#"{"type":"ss","server":"node.example.org"}"#).contains("node.example.org"));
}

#[test]
fn one_host_masks_to_one_placeholder() {
    let url = redact("download https://Sub.Example.com/link failed");
    let masked = private_host("sub.example.com");
    assert!(url.contains(&masked), "{url}");
    for spelling in ["SUB.EXAMPLE.COM", "sub.example.com.", "[sub.example.com]"] {
        assert_eq!(private_host(spelling), masked, "{spelling}");
    }
    assert_eq!(private_host("例子.cn"), private_host("xn--fsqu00a.cn"), "Unicode and IDNA forms");
}

#[test]
fn all_proxy_protocol_hosts_and_escaped_secrets_are_redacted() {
    for kind in [
        "ssr",
        "shadowsocksr",
        "hysteria",
        "tuic",
        "tuic-v5",
        "juicity",
        "mieru",
        "wireguard",
        "snell",
        "ssh",
        "masque",
        "trust-tunnel",
        "trusttunnel",
        "socks5",
        "socks5-tls",
        "http",
        "https",
        "http2",
    ] {
        let out = redact(&format!("A = {kind}, edge.private.example, 443, password=secret"));
        assert_clean(&out, &["edge.private.example", "secret"]);
    }
    for value in [r#"password="first\"escaped-last""#, r#"{"password":"first\\middle\"escaped-last"}"#, "password: 'first''escaped-last'"] {
        assert_clean(&redact(value), &["first", "middle", "escaped-last"]);
    }
}

#[test]
fn global_node_library_and_independent_subscriptions_contribute_private_hosts() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-diag-library-{}", rand::random::<u64>())));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join("profile.conf");
    fs::write(&path, "[Subscription]\nProfile = policy-path=profile-nodes.txt\n[Rule]\nFINAL,DIRECT\n").unwrap();
    fs::write(
        dir.join(crate::subscription::NODE_LIBRARY_FILE),
        "[Subscription]\nLibrary = policy-path=library-nodes.txt\n[Proxy]\nManual = snell, manual.private.example, 443, psk=secret, version=4\n",
    )
    .unwrap();
    fs::write(dir.join("profile-nodes.txt"), "trojan://secret@profile.private.example:443#Node").unwrap();
    fs::write(dir.join("library-nodes.txt"), "trojan://secret@library.private.example:443#Node").unwrap();
    let servers = bundle_servers(path.to_str());
    let text = redact_servers("manual.private.example profile.private.example library.private.example", &servers);
    assert_clean(&text, &["manual.private.example", "profile.private.example", "library.private.example"]);
}

#[cfg(target_os = "macos")] // zips with /usr/bin/ditto
#[test]
fn subscription_node_hosts_are_removed_from_config_and_bundle_logs() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-diag-servers-{}", std::process::id())));
    fs::create_dir_all(dir.join("bundle/logs")).unwrap();
    let subscription = "trojan://secret@edge.private.example:443#HK\nvless://test@203.0.113.19:443#JP\ntrojan://p@[2001:db8::19]:443#SG\n";
    fs::write(dir.join("nodes.txt"), subscription).unwrap();
    let config = "[Proxy]\nNode = trojan, inline.private.example, 443, password=secret\n[Subscription]\nSub = policy-path=nodes.txt\nRemote = policy-path=https://subscriptions.private.example/link/token\n[Proxy Group]\nG = select, use=Sub\n[Rule]\nFINAL,G\n";
    let path = dir.join("profile.conf");
    fs::write(&path, config).unwrap();
    let log = "connect to edge.private.example:443 failed; server 203.0.113.19; [2001:db8::19]:443; resolving inline.private.example; subscriptions.private.example\n";
    write_redacted(&dir.join("bundle/config.conf"), config).unwrap();
    write_redacted(&dir.join("bundle/logs/core.log"), log).unwrap();
    let servers = bundle_servers(path.to_str());
    redact_bundle(&dir.join("bundle"), &servers).unwrap();
    for file in ["config.conf", "logs/core.log"] {
        let text = fs::read_to_string(dir.join("bundle").join(file)).unwrap();
        assert_clean(&text, &["secret", "edge.private.example", "203.0.113.19", "2001:db8::19", "inline.private.example", "subscriptions.private.example"]);
    }
    // Verify the actual exported ZIP payload, rather than only the source strings.
    let out = dir.join("bundle.zip");
    zip(&dir.join("bundle"), &out).unwrap();
    let bytes = Command::new("/usr/bin/unzip").arg("-p").arg(out).output().unwrap();
    assert!(bytes.status.success());
    assert_clean(&String::from_utf8(bytes.stdout).unwrap(), &["private.example", "203.0.113.19", "2001:db8::19", "secret"]);
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn share_links() {
    let links = [
        "ss://YWVzLTI1Ni1nY206c2VjcmV0@1.2.3.4:8388#HK",
        "ss://aes-256-gcm:plainpw@1.2.3.4:8388",
        "vmess://eyJhZGQiOiJ2LmV4YW1wbGUuY29tIiwiaWQiOiJzZWNyZXQifQ==",
        "vless://b831381d-6324-4d53-ad4f-8cda48b30811@l.example.com:443?security=reality&pbk=PubKeyXyz123&sid=ab12#JP",
        "trojan://trojanpw@t.example.com:443?sni=t.example.com#US",
        "hysteria2://hypw@h.example.com:443?obfs=salamander&obfs-password=obfspw#SG",
        "hy2://hypw@h.example.com:443/?insecure=1",
        "tuic://tuicuser:tuicpw@x.example.com:443",
    ];
    for l in links {
        let out = redact(&format!("imported {l} ok"));
        assert_clean(&out, &["YWVz", "plainpw", "eyJh", UUID, "PubKeyXyz123", "trojanpw", "hypw", "obfspw", "tuicpw", "@"]);
        assert!(out.ends_with(" ok"), "{out}");
    }
}

#[test]
fn subscription_urls() {
    let cases = [
        ("policy-path=https://sub.example.com/api/v1/client/subscribe?token=abcdef123456", "abcdef123456"),
        ("policy-path=https://sub.example.com/link/AbC9xYz8QwE7?format=yaml", "AbC9xYz8QwE7"),
        ("fetching https://user:pw123@sub.example.com/s/xyz", "pw123"),
        ("GET https://sub.example.com/sub/8f3e2a1b9c7d6e5f", "8f3e2a1b9c7d6e5f"),
        ("url=https://example.com/s#frag-token", "frag-token"),
    ];
    for (input, secret) in cases {
        let out = redact(input);
        assert_clean(&out, &[secret, "sub.example.com", "example.com"]);
        assert!(out.contains("host-") && out.contains(".com"), "{out}");
    }
    // URL structure stays readable, while hosts remain private.
    assert!(redact("https://1.1.1.1/dns-query").ends_with("/dns-query"));
    assert!(redact("http://www.gstatic.com/generate_204").ends_with("/generate_204"));
    assert_eq!(redact("file:///Users/me/rules.list"), "file:///Users/me/rules.list");
}

#[test]
fn yaml_yaml_and_json() {
    let yaml = format!(
        "proxies:\n  - {{name: a, type: ss, server: 1.2.3.4, port: 1, cipher: aes-128-gcm, password: yamlpw}}\n  - name: b\n    type: vless\n    uuid: {UUID}\n    reality-opts:\n      public-key: pkvalue\n      short-id: sid9\n    auth-str: authval\n"
    );
    let out = redact(&yaml);
    assert_clean(&out, &["yamlpw", UUID, "pkvalue", "sid9", "authval"]);
    assert!(out.contains("cipher: aes-128-gcm"));
    let json = r#"{"clients":[{"id":"b831381d-6324-4d53-ad4f-8cda48b30811","password":"jsonpw"}],"privateKey":"privk"}"#;
    assert_clean(&redact(json), &["jsonpw", UUID, "privk"]);
}

#[test]
fn mitm_and_misc_keys() {
    let text = "[MITM]\nca-passphrase = capass\nca-p12 = MIIKbase64blob\n[General]\napi-token=apitok\nX-Secret: hdrsecret\n";
    assert_clean(&redact(text), &["capass", "MIIKbase64blob", "apitok", "hdrsecret"]);
    // Non-secret keys and already-masked values are left alone; idempotent.
    assert_eq!(redact("skip-cert-verify=true"), "skip-cert-verify=true");
    let once = redact("password=x, uuid=y");
    assert_eq!(redact(&once), once);
}

#[test]
fn quoted_spaced_and_boolean_values() {
    assert_clean(&redact(r#"password="&secret1""#), &["secret1"]);
    assert_clean(&redact(r#"password="alpha beta""#), &["alpha", "beta"]);
    assert_clean(&redact("password: 'gamma delta'"), &["gamma", "delta"]);
    assert_clean(&redact("password=true, token=false"), &["true", "false"]);
    assert_eq!(redact(r#""password":"a b""#), format!(r#""password":"{MASK}""#));
    let once = redact(r#"password="x y""#);
    assert_eq!(redact(&once), once);
}

#[test]
fn log_open_replaces_symlink() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-symlink-{}", std::process::id())));
    let _ = fs::remove_dir_all(&dir);
    fs::create_dir_all(&dir).unwrap();
    let victim = dir.join("victim.txt");
    fs::write(&victim, "keep").unwrap();
    std::os::unix::fs::symlink(&victim, dir.join(LOG_NAME)).unwrap();
    let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
    log.write_file(b"hello\n").unwrap();
    assert_eq!(fs::read_to_string(&victim).unwrap(), "keep");
    assert!(!fs::symlink_metadata(dir.join(LOG_NAME)).unwrap().file_type().is_symlink());
    // A hard link to another file is replaced too.
    drop(log);
    fs::remove_file(dir.join(LOG_NAME)).unwrap();
    fs::hard_link(&victim, dir.join(LOG_NAME)).unwrap();
    let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
    log.write_file(b"hello\n").unwrap();
    assert_eq!(fs::read_to_string(&victim).unwrap(), "keep");
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn archive_names_give_their_cut_time_and_bundles_take_only_the_last_72_hours() {
    assert_eq!(archive_time("core-19700102T000001Z.log.gz"), Some(UNIX_EPOCH + Duration::from_secs(86_401)));
    assert_eq!(archive_time("core-20261205T063000Z-2.log.gz"), archive_time("events-20261205T063000Z.log"));
    assert_eq!(archive_time("core.log"), None);
    assert_eq!(archive_time("core-2026-12-05.log.gz"), None);
    let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-archives-{}", rand::random::<u64>())));
    let (src, dst) = (base.join("src"), base.join("dst"));
    fs::create_dir_all(&src).unwrap();
    let now = archive_time("core-20261205T120000Z.log.gz").unwrap();
    let gz = |text: &str| {
        let mut e = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        std::io::Write::write_all(&mut e, text.as_bytes()).unwrap();
        e.finish().unwrap()
    };
    fs::write(src.join("core-20261205T060000Z.log.gz"), gz("recent password=hunter2\n")).unwrap();
    fs::write(src.join("core-20261201T060000Z.log.gz"), gz("old\n")).unwrap();
    fs::write(src.join("core-20261205T070000Z.log.gz"), b"not gzip").unwrap();
    assert_eq!(copy_archives_redacted(&src, &dst, now).unwrap(), 2);
    let recent = fs::read_to_string(dst.join("core-20261205T060000Z.log")).unwrap();
    assert!(recent.starts_with("recent") && !recent.contains("hunter2"), "unpacked and redacted: {recent}");
    assert!(!dst.join("core-20261201T060000Z.log").exists(), "older than 72 hours stays out");
    assert!(fs::read_to_string(dst.join("core-20261205T070000Z.log")).unwrap().starts_with("# could not unpack"));
    assert!(protected_store_state(&base.join("missing")).contains("not protected"));
    assert!(protected_store_state(&src).contains("not protected"));
}

#[test]
fn copy_skips_symlinks() {
    let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-copy-{}", std::process::id())));
    let _ = fs::remove_dir_all(&base);
    let (src, dst) = (base.join("src"), base.join("dst"));
    fs::create_dir_all(&src).unwrap();
    fs::write(base.join("secret.pem"), "PRIVATE").unwrap();
    fs::write(src.join("a.log"), "ok").unwrap();
    std::os::unix::fs::symlink(base.join("secret.pem"), src.join("b.log")).unwrap();
    assert_eq!(copy_dir_redacted(&src, &dst, |_| true).unwrap(), 1);
    assert!(!dst.join("b.log").exists());
    fs::remove_dir_all(&base).unwrap();
}

#[cfg(target_os = "macos")] // zips with /usr/bin/ditto
#[test]
fn zip_excludes_resource_forks_and_extended_attributes() {
    let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-zip-{}", std::process::id())));
    let root = base.join("diagnostics");
    fs::create_dir_all(&root).unwrap();
    let config = root.join("config.conf");
    fs::write(&config, "[General]\n").unwrap();
    for attribute in ["com.apple.ResourceFork", "com.apple.metadata:test"] {
        assert!(Command::new("/usr/bin/xattr").args(["-w", attribute, "metadata"]).arg(&config).status().unwrap().success());
    }
    let out = base.join("diagnostics.zip");
    zip(&root, &out).unwrap();
    let listing = Command::new("/usr/bin/unzip").arg("-Z1").arg(&out).output().unwrap();
    assert!(listing.status.success());
    let names = String::from_utf8(listing.stdout).unwrap();
    assert!(names.lines().any(|name| name == "diagnostics/config.conf"));
    for name in names.lines() {
        assert!(!name.split('/').any(|part| part.starts_with("._") || part == "__MACOSX"), "unexpected metadata entry: {name}");
    }
    fs::remove_dir_all(&base).unwrap();
}

#[cfg(target_os = "macos")] // zips with /usr/bin/ditto
#[test]
fn concurrent_exports_dont_collide() {
    let base = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-exp-{}", std::process::id())));
    let _ = fs::remove_dir_all(&base);
    fs::create_dir_all(&base).unwrap();
    let outs: Vec<PathBuf> = (0..3).map(|i| base.join(format!("o{i}.zip"))).collect();
    let logs = base.join("logs");
    fs::create_dir(&logs).unwrap();
    fs::write(logs.join("sluice.log"), "a line\n").unwrap();
    let hs: Vec<_> = outs
        .iter()
        .cloned()
        .map(|out| {
            let sources = Sources { logs: logs.clone(), protected: base.join("protected"), system_reports: Vec::new() };
            std::thread::spawn(move || export_from(&sources, &out, None))
        })
        .collect();
    for h in hs {
        h.join().unwrap().unwrap();
    }
    assert!(outs.iter().all(|o| fs::metadata(o).is_ok_and(|m| m.len() > 0)));
    fs::remove_dir_all(&base).unwrap();
}

#[test]
fn rotation_caps_size_and_count() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-rot-{}", std::process::id())));
    let _ = fs::remove_dir_all(&dir);
    let mut log = RotatingLog::open(&dir, 100, 2).unwrap();
    for i in 0..50 {
        log.write_file(format!("line {i:03} padding padding\n").as_bytes()).unwrap();
    }
    let mut names: Vec<String> = fs::read_dir(&dir).unwrap().map(|e| e.unwrap().file_name().to_string_lossy().into()).collect();
    names.sort();
    assert_eq!(names, ["sluice.1.log", "sluice.2.log", "sluice.log"]);
    for n in &names {
        assert!(fs::metadata(dir.join(n)).unwrap().len() <= 100);
    }
    assert!(fs::read_to_string(dir.join("sluice.log")).unwrap().contains("line 049"));
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn one_oversized_log_write_still_respects_every_file_limit() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-large-log-{}", rand::random::<u64>())));
    let mut log = RotatingLog::open(&dir, 100, 2).unwrap();
    log.write_file(&vec![b'x'; 999]).unwrap();
    assert_eq!(fs::read_dir(&dir).unwrap().count(), 3);
    for entry in fs::read_dir(&dir).unwrap() {
        assert!(entry.unwrap().metadata().unwrap().len() <= 100);
    }
    assert_eq!(fs::read(dir.join(LOG_NAME)).unwrap().len(), 99);
}

#[test]
fn a_deleted_log_and_folder_come_back() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-gone-{}", std::process::id())));
    let _ = fs::remove_dir_all(&dir);
    let mut log = RotatingLog::open(&dir, 1 << 20, 2).unwrap();
    log.write_file(b"before\n").unwrap();
    fs::remove_dir_all(&dir).unwrap(); // a cleanup tool
    log.checked -= std::time::Duration::from_secs(10);
    log.write_file(b"after\n").unwrap();
    assert_eq!(fs::read_to_string(dir.join("sluice.log")).unwrap(), "after\n");
    fs::remove_dir_all(&dir).unwrap();
}

#[test]
fn crash_report_redacts_config() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-crash-{}", std::process::id())));
    fs::create_dir_all(&dir).unwrap();
    let cfg = dir.join("c.conf");
    fs::write(&cfg, "[Proxy]\nA = trojan, h, 443, password=crashpw\n").unwrap();
    let r = crash_report("boom at https://sub.example.com/x?token=t0k", Some(cfg.to_str().unwrap()));
    assert!(r.contains("1 proxies") && r.contains("backtrace:") && r.contains(VERSION));
    assert_clean(&r, &["crashpw", "t0k"]);
    fs::remove_dir_all(&dir).unwrap();
}
