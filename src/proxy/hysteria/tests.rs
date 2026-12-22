use super::*;

#[test]
fn excessive_bandwidth_is_rejected_in_both_protocol_versions() {
    for kind in ["hysteria", "hysteria2"] {
        for rates in [format!("up={},down=10", u64::MAX), format!("up=10,down={}", u64::MAX)] {
            let auth = if kind == "hysteria" { "auth=p" } else { "password=p" };
            let (_, definition) = crate::config::parse_proxy(&format!("HY={kind},host.example,443,{auth},{rates}")).unwrap();
            assert!(crate::router::build_outbound("HY", &definition).err().unwrap().to_string().contains("bandwidth"));
        }
    }
    assert_eq!(rate_bps(100).unwrap(), 12_500_000);
}

#[test]
fn hello_and_request_layouts_match_struc() {
    let hello = client_hello(10 * MBPS, 50 * MBPS, b"pw");
    assert_eq!(hello[0], 3);
    assert_eq!(&hello[1..9], &(1_250_000u64).to_be_bytes());
    assert_eq!(&hello[9..17], &(6_250_000u64).to_be_bytes());
    assert_eq!(&hello[17..], &[0, 2, b'p', b'w']);
    assert_eq!(client_request(false, Some(&Target::new("example.com", 443))), [&[0u8, 0, 11][..], b"example.com", &[1, 187]].concat());
    assert_eq!(client_request(false, Some(&Target::new("[2001:db8::1]", 53)))[3..14], *b"2001:db8::1");
    assert_eq!(client_request(true, None), [1, 0, 0, 0, 0]);
}

#[tokio::test]
async fn server_answers_parse() {
    let mut hello = vec![1u8];
    hello.extend_from_slice(&1u64.to_be_bytes());
    hello.extend_from_slice(&2u64.to_be_bytes());
    hello.extend_from_slice(&[0, 2, b'o', b'k']);
    assert_eq!(read_server_hello(&mut &hello[..]).await.unwrap(), (true, 2, "ok".into()));
    let response = [0u8, 0, 0, 0, 7, 0, 3, b'b', b'a', b'd'];
    assert_eq!(read_server_response(&mut &response[..]).await.unwrap(), (false, 7, "bad".into()));
}

#[test]
fn outgoing_fragments_never_truncate_or_exceed_the_capacity() {
    let target = Target::new("example.com", 53);
    let header = header_size("example.com");
    assert_eq!(build_messages(1, &target, b"", header, 1).len(), 1);
    assert!(build_messages(1, &target, b"x", header, 1).is_empty());
    assert!(build_messages(1, &target, &[0; 256], header + 1, 1).is_empty());
    assert!(build_messages(1, &target, &vec![0; crate::udp::MAX_PACKET + 1], 1200, 1).is_empty());
}

#[test]
fn udp_messages_fragment_and_parse() {
    let target = Target::new("1.1.1.1", 53);
    let small = build_messages(9, &target, b"query", 1200, 5);
    assert_eq!(small.len(), 1);
    let m = parse_message(&small[0]).unwrap();
    assert_eq!((m.session, m.host.as_str(), m.port, m.msg_id, m.frag_id, m.frag_count, m.data.as_slice()), (9, "1.1.1.1", 53, 0, 0, 1, &b"query"[..]));
    let payload: Vec<u8> = (0..3000u32).map(|i| i as u8).collect();
    let parts = build_messages(9, &target, &payload, 1200, 0);
    assert!(parts.len() == 3 && parts.iter().all(|d| d.len() <= 1200));
    let mut joined = Vec::new();
    for (i, d) in parts.iter().enumerate() {
        let m = parse_message(d).unwrap();
        assert_eq!((m.msg_id, m.frag_id, m.frag_count), (1, i as u8, 3), "fragments need a non-zero id");
        joined.extend(m.data);
    }
    assert_eq!(joined, payload);
}

#[test]
fn rates() {
    assert_eq!(parse_rate_mbps("50").unwrap(), 50);
    assert_eq!(parse_rate_mbps("100 Mbps").unwrap(), 105);
    assert_eq!(parse_rate_mbps("20Mbps").unwrap(), 21);
    assert_eq!(parse_rate_mbps("1 Gbps").unwrap(), 1074);
    assert_eq!(parse_rate_mbps("10 MBps").unwrap(), 84);
    assert!(parse_rate_mbps("fast").is_err());
    assert!(parse_rate_mbps("10 Mbit").is_err());
}
