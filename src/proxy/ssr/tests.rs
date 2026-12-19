use super::*;

#[tokio::test]
async fn owner_close_cancels_blocked_udp_send() {
    for protocol in PROTOCOLS {
        let config = Config::new("127.0.0.1".into(), 12345, "aes-256-cfb", "pw", protocol, "7:userkey", "plain", "").unwrap();
        let client = SsrServer::new(config).unwrap();
        crate::udp::assert_owner_close_cancels_blocked_udp_send(|network| async { crate::quic_pipe::through(network, client.open_udp()).await.unwrap() }).await;
    }
}

#[tokio::test]
async fn dropping_the_app_stream_releases_a_silent_peer_for_every_protocol() {
    for protocol in PROTOCOLS {
        let config = Config::new("must-not-dial.invalid".into(), 443, "aes-128-cfb", "secret", protocol, "", "plain", "").unwrap();
        let node = SsrServer::new(config).unwrap();
        let (raw, _peer) = tokio::io::duplex(65536);
        let (closed, released) = tokio::sync::oneshot::channel::<()>();
        let raw = crate::util::keep_stream(Box::new(raw), closed);
        let stream = crate::transport::through(raw, node.connect(&Target::new("example.test", 443))).await.unwrap();
        drop(stream);
        tokio::time::timeout(std::time::Duration::from_secs(1), released)
            .await
            .expect("dropping an SSR stream must release both halves of a silent peer")
            .unwrap_err();
    }
}

#[test]
fn names_and_links() {
    let c = Config::new("h".into(), 1, "AES-256-CFB", "pw", "auth_aes128_md5", "", "http_simple_compatible", "a.com").unwrap();
    assert_eq!((c.method.as_str(), c.obfs.as_str()), ("aes-256-cfb", "http_simple"));
    assert!(Config::new("h".into(), 1, "aes-256-gcm", "pw", "origin", "", "plain", "").is_err());
    assert!(Config::new("h".into(), 1, "aes-256-cfb", "pw", "auth_chain_c", "", "plain", "").is_err());
    assert!(Config::new("h".into(), 1, "aes-256-cfb", "pw", "origin", "", "random_head", "").is_err());

    // server:port:protocol:method:obfs:base64(password)/?obfsparam=..&protoparam=..&remarks=..
    let enc = |s: &str| base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(s);
    let inner = format!(
        "1.2.3.4:8388:auth_chain_a:chacha20-ietf:tls1.2_ticket_auth:{}/?obfsparam={}&protoparam={}&remarks={}",
        enc("p@ss"),
        enc("cloudflare.com"),
        enc("12:key"),
        enc("香港 01")
    );
    let (name, c) = parse_link(&format!("ssr://{}", enc(&inner))).unwrap();
    assert_eq!(name.as_deref(), Some("香港 01"));
    assert_eq!(c, Config::new("1.2.3.4".into(), 8388, "chacha20-ietf", "p@ss", "auth_chain_a", "12:key", "tls1.2_ticket_auth", "cloudflare.com").unwrap());
    let inner = format!("2001:db8::1:443:origin:aes-128-ctr:plain:{}", enc("x"));
    let (_, c) = parse_link(&format!("ssr://{}", enc(&inner))).unwrap();
    assert_eq!((c.server.as_str(), c.port), ("2001:db8::1", 443));
}

#[test]
fn stream_ciphers_round_trip_in_pieces() {
    for m in METHODS {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", key_len(m));
        let iv = random_bytes(iv_len(m));
        let msg: Vec<u8> = (0..5000u32).map(|i| i as u8).collect();
        let mut data = msg.clone();
        let (mut e, mut d) = (stream_cipher(m, &key, &iv, true), stream_cipher(m, &key, &iv, false));
        e(&mut data[..7]);
        e(&mut data[7..3001]);
        e(&mut data[3001..]);
        if *m != "none" {
            assert_ne!(data, msg, "{m}");
        }
        d(&mut data[..2000]);
        d(&mut data[2000..]);
        assert_eq!(data, msg, "{m}");
    }
    // AES-128-CFB matches the NIST SP 800-38A F.3.13 vector.
    let key = hex::decode("2b7e151628aed2a6abf7158809cf4f3c").unwrap();
    let iv = hex::decode("000102030405060708090a0b0c0d0e0f").unwrap();
    let mut b = hex::decode("6bc1bee22e409f96e93d7e117393172a").unwrap();
    stream_cipher("aes-128-cfb", &key, &iv, true)(&mut b);
    assert_eq!(hex::encode(b), "3b3fd92eb72dad20333449f8e83cfb4a");
}

#[test]
fn xorshift_matches_the_reference_sequence() {
    let mut r = XorShift { s: [1, 2] };
    // x=1,y=2: s0=2; x^=x<<23 → 0x800001; x^=y^(x>>17)^(y>>26) → 0x800001^2^0x40^0 = 0x800043
    assert_eq!(r.next(), 0x800043 + 2);
    assert_eq!(r.s, [2, 0x800043]);
}

/// The server side of auth_aes128 frames, written from the protocol description, to
/// check the client's encoder and decoder against each other.
#[test]
fn auth_aes128_frames() {
    for sha1 in [false, true] {
        let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 16);
        let iv = random_bytes(16);
        let mut client = AuthAes128::new(sha1, &key, &iv, "", ([1, 2, 3, 4], 7), 0);
        let mut out = Vec::new();
        let addr = [3u8, 11, b'e', b'x', b'a', b'm', b'p', b'l', b'e', b'.', b'c', b'o', b'm', 1, 187];
        client.encode(&[&addr[..], b"GET / HTTP/1.1\r\n\r\n"].concat(), &mut out);
        // Auth packet: header MAC, AES block and trailing MAC check out.
        let mac_key = [iv.as_slice(), &key].concat();
        assert_eq!(&out[1..7], &client.mac(&mac_key, &[&out[..1]])[..6]);
        let plain_key = md5(&[format!("{}{}", b64_std(&key), client.salt).as_bytes()]);
        let mut block = aes::cipher::generic_array::GenericArray::clone_from_slice(&out[11..27]);
        aes::cipher::BlockDecrypt::decrypt_block(&aes::Aes128::new((&plain_key).into()), &mut block);
        assert_eq!(&block[4..8], &[1, 2, 3, 4]);
        assert_eq!(u32::from_le_bytes(block[8..12].try_into().unwrap()), 7);
        let total = u16::from_le_bytes([block[12], block[13]]) as usize;
        assert_eq!(&out[total - 4..total], &client.mac(&key, &[&out[..total - 4]])[..4]);

        // A server reply in the data framing decodes; a corrupted one is refused.
        let mut server = AuthAes128::new(sha1, &key, &iv, "", ([0; 4], 0), 0);
        server.user_key = client.user_key.clone();
        let mut reply = Vec::new();
        server.pack_data(b"HTTP/1.1 200 OK\r\n\r\n", 20, &mut reply);
        server.pack_data(&[9u8; 3000], 3000, &mut reply);
        let mut plain = Vec::new();
        let mut partial = reply[..10].to_vec();
        client.decode(&mut partial, &mut plain).unwrap();
        assert!(plain.is_empty());
        partial.extend_from_slice(&reply[10..]);
        client.decode(&mut partial, &mut plain).unwrap();
        assert_eq!(plain, [&b"HTTP/1.1 200 OK\r\n\r\n"[..], &[9u8; 3000]].concat());
        let mut bad = reply.clone();
        bad[3] ^= 1;
        let mut fresh = AuthAes128::new(sha1, &key, &iv, "", ([0; 4], 0), 0);
        fresh.user_key = client.user_key.clone();
        assert!(fresh.decode(&mut bad, &mut Vec::new()).is_err());
    }
}

/// auth_chain_a: a server mirror built from the client's state decodes the client's
/// frames, and the client decodes the mirror's (including the leading MSS).
#[test]
fn auth_chain_a_frames() {
    let key = crate::proxy::ss::evp_bytes_to_key(b"pw", 32);
    let iv = random_bytes(12);
    let mut client = AuthChainA::new(&key, &iv, "5:userkey", ([1, 2, 3, 4], 9), 0);
    assert_eq!(client.user_key, b"userkey");
    assert_eq!(client.user_id, 5u32.to_le_bytes());
    let mut out = Vec::new();
    client.encode(&[1, 1, 2, 3, 4, 0, 80], &mut out);
    client.encode(&[7u8; 4000], &mut out);
    // Header: random, client hash, uid, AES block, server hash.
    assert_eq!(&out[4..12], &hmac_md5(&[iv.as_slice(), &key].concat(), &[&out[..4]])[..8]);
    let lch = hmac_md5(&[iv.as_slice(), &key].concat(), &[&out[..4]]);
    let uid = u32::from_le_bytes(out[12..16].try_into().unwrap()) ^ u32::from_le_bytes(lch[8..12].try_into().unwrap());
    assert_eq!(uid, 5);

    // Mirror: decode the client's frames the way a server does.
    let rc4_key = md5(&[format!("{}{}", b64_std(b"userkey"), b64_std(&lch)).as_bytes()]);
    let mut dec = rc4(&rc4_key);
    let (mut last, mut rng, mut id, mut pos, mut got) = (lch, XorShift::default(), 1u32, 36usize, Vec::new());
    while pos < out.len() {
        let len = (u16::from_le_bytes([out[pos], out[pos + 1]]) ^ u16::from_le_bytes([last[14], last[15]])) as usize;
        let r = chain_rand_len(len, &last, &mut rng);
        let start = if len > 0 && r > 0 { 2 + chain_start_pos(r, &mut rng) } else { 2 };
        let hash = hmac_md5(&[&b"userkey"[..], &id.to_le_bytes()].concat(), &[&out[pos..pos + 2 + len + r]]);
        assert_eq!(&hash[..2], &out[pos + 2 + len + r..pos + 4 + len + r]);
        let mut data = out[pos + start..pos + start + len].to_vec();
        dec(&mut data);
        got.extend(data);
        last = hash;
        id += 1;
        pos += 4 + len + r;
    }
    assert_eq!(got, [&[1u8, 1, 2, 3, 4, 0, 80][..], &[7u8; 4000]].concat());

    // Server → client: the mirror encodes with the server hash chain.
    let mut enc = rc4(&rc4_key);
    let (mut last, mut rng) = (client.last_server_hash, XorShift::default());
    let mut reply = Vec::new();
    for (i, chunk) in [&[0x05u8, 0xb4, b'h', b'i'][..], b" there"].iter().enumerate() {
        let mut data = chunk.to_vec();
        enc(&mut data);
        let start = reply.len();
        reply.extend_from_slice(&((data.len() as u16) ^ u16::from_le_bytes([last[14], last[15]])).to_le_bytes());
        let r = chain_rand_len(data.len(), &last, &mut rng);
        let s = chain_start_pos(r, &mut rng);
        reply.extend(random_bytes(s));
        reply.extend(&data);
        reply.extend(random_bytes(r - s));
        last = hmac_md5(&[&b"userkey"[..], &(i as u32 + 1).to_le_bytes()].concat(), &[&reply[start..]]);
        reply.extend_from_slice(&last[..2]);
    }
    let mut plain = Vec::new();
    client.decode(&mut reply, &mut plain).unwrap();
    assert_eq!(plain, b"hi there");
}

#[test]
fn http_obfs_request_and_response() {
    let mut o = Obfs::Http { post: false, host: "1.2.3.4".into(), port: 8080, param: "a.com,b.com".into(), iv_len: 16, sent: false, response_done: false };
    let first: Vec<u8> = (0..200u8).collect();
    let wire = o.encode(&first);
    let text = String::from_utf8_lossy(&wire);
    assert!(text.starts_with("GET /%00%01%02"), "{text}");
    assert!(text.contains("\r\nHost: a.com:8080\r\n") || text.contains("\r\nHost: b.com:8080\r\n"));
    let head_end = wire.windows(4).position(|w| w == b"\r\n\r\n").unwrap() + 4;
    let encoded = text[5..text.find(" HTTP/1.1").unwrap()].len() / 3;
    assert!((46..=110).contains(&encoded), "{encoded}");
    assert_eq!(&wire[head_end..], &first[encoded..]);
    assert_eq!(o.encode(b"next"), b"next");
    let mut buf = b"HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n".to_vec();
    assert!(o.decode(&mut buf).unwrap().is_empty());
    buf.extend_from_slice(b"\r\nbody");
    assert_eq!(o.decode(&mut buf).unwrap(), b"body");
    buf.extend_from_slice(b"more");
    assert_eq!(o.decode(&mut buf).unwrap(), b"more");

    let mut o =
        Obfs::Http { post: true, host: "h".into(), port: 80, param: "x.com#User-Agent: test\\nX-A: 1".into(), iv_len: 0, sent: false, response_done: false };
    let text = String::from_utf8(o.encode(b"abc")).unwrap();
    assert_eq!(text, "POST /%61%62%63 HTTP/1.1\r\nHost: x.com\r\nUser-Agent: test\r\nX-A: 1\r\n\r\n");
}

#[test]
fn tls_obfs_records() {
    let mut o = Obfs::Tls;
    let data = random_bytes(10_000);
    let mut wire = o.encode(&data);
    assert!(wire.len() > data.len());
    assert_eq!(o.decode(&mut wire).unwrap(), data);
    assert_eq!(tls_host("a.com,b.com", "1.2.3.4").len(), 5);
    assert_eq!(tls_host("", "1.2.3.4"), "");
}

/// End to end over an in-memory server that mirrors the TLS obfs and origin protocol.
#[tokio::test]
async fn tls_obfs_handshake_against_a_mirror() {
    let (raw, mut s) = tokio::io::duplex(65536);
    let config = Config::new("must-not-dial.invalid".into(), 443, "aes-256-cfb", "pw", "origin", "", "tls1.2_ticket_auth", "cdn.example").unwrap();
    let server = SsrServer::new(config).unwrap();
    let key = server.key.clone();
    let client_id = server.tls_client_id;
    let mirror = tokio::spawn(async move {
        let mac_key = [key.as_slice(), &client_id].concat();
        let mac = |d: &[u8]| hmac_sha1(&mac_key, &[d])[..10].to_vec();
        let mut header = [0u8; 5];
        s.read_exact(&mut header).await.unwrap();
        let mut hello = vec![0u8; u16::from_be_bytes([header[3], header[4]]) as usize];
        s.read_exact(&mut hello).await.unwrap();
        // Client random: time + 18 random + MAC; session ID is the client ID.
        assert_eq!(&hello[28..38], &mac(&hello[6..28])[..]);
        assert_eq!(&hello[39..71], &client_id);
        assert!(hello.windows(11).any(|w| w == b"cdn.example"));
        let mut sh = vec![0x03, 0x03];
        let mut random = random_bytes(22);
        let tag = mac(&random);
        random.extend(tag);
        sh.extend(random);
        sh.push(32);
        sh.extend_from_slice(&client_id);
        sh.extend(hex::decode("c02f000005ff01000100").unwrap());
        let mut flight = vec![0x16, 0x03, 0x03];
        flight.extend_from_slice(&((sh.len() + 4) as u16).to_be_bytes());
        flight.extend_from_slice(&[0x02, 0x00]);
        flight.extend_from_slice(&(sh.len() as u16).to_be_bytes());
        flight.extend(sh);
        flight.extend(hex::decode("14030300010116030300200000").unwrap()[..11].to_vec());
        flight.extend(random_bytes(22));
        let tag = mac(&flight);
        flight.extend(tag);
        s.write_all(&flight).await.unwrap();
        // Client finish: CCS + 32-byte Finished with a MAC over everything before it.
        let mut fin = [0u8; 43];
        s.read_exact(&mut fin).await.unwrap();
        assert_eq!(&fin[33..], &mac(&fin[..33])[..]);
        // Then records: IV + AES-256-CFB(SOCKS address + data).
        let mut obfs = Obfs::Tls;
        let mut raw = Vec::new();
        let mut plain = Vec::new();
        let mut dec: Option<Xform> = None;
        let mut buf = [0u8; 4096];
        while plain.len() < 7 + 5 {
            let n = s.read(&mut buf).await.unwrap();
            raw.extend_from_slice(&buf[..n]);
            let mut p = obfs.decode(&mut raw).unwrap();
            if dec.is_none() {
                let iv: Vec<u8> = p.drain(..16).collect();
                dec = Some(stream_cipher("aes-256-cfb", &key, &iv, false));
            }
            dec.as_mut().unwrap()(&mut p);
            plain.extend(p);
        }
        assert_eq!(&plain[..7], &[1, 10, 0, 0, 1, 0, 80]);
        assert_eq!(&plain[7..], b"hello");
        let iv = random_bytes(16);
        let mut reply = b"world".to_vec();
        stream_cipher("aes-256-cfb", &key, &iv, true)(&mut reply);
        s.write_all(&obfs.encode(&[iv, reply].concat())).await.unwrap();
    });
    let mut stream = crate::transport::through(Box::new(raw), server.connect(&Target::new("10.0.0.1", 80))).await.unwrap();
    stream.write_all(b"hello").await.unwrap();
    let mut got = [0u8; 5];
    stream.read_exact(&mut got).await.unwrap();
    assert_eq!(&got, b"world");
    mirror.await.unwrap();
}
