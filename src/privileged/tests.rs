use super::*;

/// netops writes only its template: the system's check by its account, the login page's
/// addresses on 80/443, the network's DNS for mDNSResponder; anything wider is refused.
#[test]
fn the_web_login_pass_is_only_its_template() {
    let ip = |a: &str| a.parse::<IpAddr>().unwrap();
    let pass = CaptivePass { interface: "en0".into(), portal: vec![ip("203.0.113.9"), ip("2001:db8::9")], dns: vec![ip("192.168.1.1")] };
    let rules = captive_rules(&pass, Some(258), Some(65)).unwrap();
    assert_eq!(
        rules.lines().filter(|l| !l.starts_with('#')).collect::<Vec<_>>(),
        [
            "pass out quick on en0 proto tcp to any port { 80, 443 } user 258 flags any no state",
            "pass out quick on en0 proto tcp to { 203.0.113.9, 2001:db8::9 } port { 80, 443 } flags any no state",
            "pass out quick on en0 proto { tcp, udp } to { 192.168.1.1 } port 53 user 65 flags any no state",
        ]
    );
    let without = captive_rules(&pass, None, None).unwrap();
    assert!(!without.contains("user"), "a missing account adds no rule, never one for everyone: {without}");
    let refused = |change: &dyn Fn(&mut CaptivePass)| {
        let mut p = pass.clone();
        change(&mut p);
        captive_rules(&p, Some(258), Some(65)).is_err()
    };
    assert!(refused(&|p| p.interface = "utun4".into()), "never Sluice's tunnel");
    assert!(refused(&|p| p.interface = "en0 all".into()), "an interface is one name");
    assert!(refused(&|p| p.interface = "lo0".into()));
    assert!(refused(&|p| p.portal.clear()), "a pass needs a login page");
    assert!(refused(&|p| p.portal = vec![ip("0.0.0.0")]), "not every address");
    assert!(refused(&|p| p.portal = vec![ip("::")]));
    assert!(refused(&|p| p.portal = vec![ip("224.0.0.1")]));
    assert!(refused(&|p| p.portal = vec![ip("198.18.0.5")]), "never Sluice's fake range");
    assert!(refused(&|p| p.portal = (1..=9).map(|n| ip(&format!("203.0.113.{n}"))).collect()), "at most eight");
    assert!(refused(&|p| p.dns = (1..=5).map(|n| ip(&format!("192.0.2.{n}"))).collect()), "at most four DNS servers");
}

/// A core that ends with the pass loaded leaves it to netops, which clears it.
#[test]
fn netops_clears_a_pass_its_core_left() {
    let (core, ops) = UnixStream::pair().unwrap();
    let calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
    let log = calls.clone();
    let server = std::thread::spawn(move || {
        serve(
            ops,
            Host {
                exec: Box::new(|_, _| bail!("unused")),
                open_utun: Box::new(|_, _, _| bail!("unused")),
                bind_udp: Box::new(|_| bail!("unused")),
                journal: crate::sysnet::DnsJournal::at(
                    std::env::temp_dir().join(format!("sluice-netops-unused-{:032x}", rand::random::<u128>())).to_string_lossy(),
                ),
                tunnel_dns: Box::new(|_| Ok(())),
                captive_pf: Box::new(move |rules| {
                    log.lock().push(rules.map(str::to_string));
                    Ok(())
                }),
            },
        )
    });
    let remote = Remote::new(core, false);
    let call = |op: Op| -> Result<String> {
        let stream = remote.stream.lock();
        let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        send(&stream, &Request { id, op }, None)?;
        let (reply, _): (Reply, Option<OwnedFd>) = receive(&stream)?;
        reply.result.map_err(|e| anyhow!(e))
    };
    let pass = CaptivePass { interface: "en0".into(), portal: vec!["203.0.113.9".parse().unwrap()], dns: vec![] };
    assert!(call(Op::CaptivePass(Some(CaptivePass { interface: "utun3".into(), ..pass.clone() }))).is_err());
    call(Op::CaptivePass(Some(pass))).unwrap();
    drop(remote);
    server.join().unwrap().unwrap();
    let calls = calls.lock();
    assert_eq!(calls.len(), 2, "loaded once, cleared once: {calls:?}");
    assert!(calls[0].as_deref().is_some_and(|r| r.contains("203.0.113.9")));
    assert_eq!(calls[1], None, "the core is gone: its pass goes with it");
}

fn s(args: &[&str]) -> Vec<String> {
    args.iter().map(|a| a.to_string()).collect()
}

#[test]
fn changing_commands_are_told_apart_from_reads() {
    assert!(is_change("route", &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"]));
    assert!(!is_change("route", &["-n", "get", "default"]));
    assert!(is_change("networksetup", &["-setdnsservers", "Wi-Fi", "198.18.0.2"]));
    assert!(!is_change("networksetup", &["-getdnsservers", "Wi-Fi"]));
    assert!(is_change("/usr/sbin/sysctl", &["-w", "net.inet.ip.forwarding=1"]));
    assert!(!is_change("/usr/sbin/sysctl", &["-n", "net.inet.ip.forwarding"]));
    assert!(is_change("ifconfig", &["utun5", "inet6", "fd00::1", "prefixlen", "64"]));
    assert!(!is_change("ifconfig", &[]));
    assert!(!is_change("netstat", &["-rn"]));
}

#[test]
fn the_whitelist_allows_what_the_core_does_and_nothing_else() {
    let own = Some("utun5");
    for args in [
        &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"][..],
        &["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun5"],
        &["-n", "change", "-inet", "-net", "128.0.0.0/1", "-interface", "utun5"],
        &["-n", "add", "-ifscope", "en0", "-net", "default", "192.168.1.1"],
        &["-n", "add", "-ifscope", "en0", "-net", "default", "-interface", "en0"],
        &["-n", "add", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::1%en0"],
        &["-n", "delete", "-ifscope", "en0", "-net", "default"],
        &["-n", "add", "-net", "203.0.113.0/24", "192.168.1.1"],
        // The shutdown deletes (`SystemGuard`'s owned routes).
        &["-n", "delete", "-net", "0.0.0.0/1", "-interface", "utun5"],
        &["-n", "delete", "-net", "203.0.113.0/24"],
        &["-n", "delete", "-inet6", "-net", "::/1", "-interface", "utun5"],
        &["-n", "delete", "-inet6", "-ifscope", "en0", "-net", "default"],
        &["-n", "add", "-inet6", "-ifscope", "en0", "-net", "default", "fe80::1"],
    ] {
        check("route", &s(args), own).unwrap_or_else(|e| panic!("{args:?}: {e:#}"));
    }
    for (args, why) in [
        (&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun9"][..], "another tunnel"),
        (&["-n", "delete", "-net", "default"], "the Mac's own default route"),
        (&["-n", "add", "-net", "default", "10.0.0.1"], "an unscoped default"),
        (&["add", "-net", "1.0.0.0/8", "10.0.0.1"], "name resolution"),
        (&["-n", "flush"], "flush"),
        (&["-n", "add", "-net", "1.0.0.0/8", "gateway.example"], "a host name"),
        (&["-n", "add", "-net", "1.0.0.0/8", "10.0.0.1", "-blackhole"], "extra flags"),
        (&["-n", "add", "-ifscope", "en0;rm", "-net", "default", "10.0.0.1"], "a bad interface"),
    ] {
        assert!(check("route", &s(args), own).is_err(), "{why}: {args:?}");
    }
    assert!(check("route", &s(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun5"]), None).is_err(), "no tunnel opened yet");
    // IPv6 held back on a network without it: exactly the two halves, on this core's own
    // tunnel, as a blackhole; and their removal.
    for half in crate::sysnet::HELD_IPV6.into_iter().chain(crate::sysnet::IPV6_BARRIER) {
        for action in ["add", "change"] {
            check("route", &s(&["-n", action, "-inet6", "-net", half, "-interface", "utun5", "-blackhole"]), own).unwrap();
        }
        check("route", &s(&["-n", "delete", "-inet6", "-net", half, "-interface", "utun5"]), own).unwrap();
    }
    check("ifconfig", &s(&["utun5", "inet6", crate::sysnet::TUN_LINK6, "prefixlen", "64"]), own).unwrap();
    for (args, why) in [
        (&["-n", "add", "-inet6", "-net", "2000::/3", "-interface", "utun5", "-blackhole"][..], "another network"),
        (&["-n", "add", "-inet", "-net", "::/2", "-interface", "utun5", "-blackhole"], "wrong address family"),
        (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun9", "-blackhole"], "another tunnel"),
        (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "en0", "-blackhole"], "a physical interface"),
        (&["-n", "add", "-inet6", "-net", "::/1", "::1", "-blackhole"], "loopback, which outlives the tunnel"),
        (&["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun5", "-reject"], "another flag"),
    ] {
        assert!(check("route", &s(args), own).is_err(), "{why}: {args:?}");
    }
    check("ifconfig", &s(&["utun5", "inet6", "fd00::1", "prefixlen", "64"]), own).unwrap();
    assert!(check("ifconfig", &s(&["en0", "inet6", "fd00::1", "prefixlen", "64"]), own).is_err());
    assert!(check("ifconfig", &s(&["utun5", "down"]), own).is_err());
    check("ifconfig", &s(&["utun5", "inet6", crate::sysnet::TUN_ADDR6, "delete"]), own).unwrap();
    assert!(check("ifconfig", &s(&["en0", "inet6", "fd00::1", "delete"]), own).is_err(), "only the core's own tunnel");
    assert!(check("ifconfig", &s(&["utun9", "inet6", "fd00::1", "delete"]), own).is_err(), "only the core's own tunnel");
    check("networksetup", &s(&["-setdnsservers", "Wi-Fi", "198.18.0.2", "fd00::2"]), own).unwrap();
    check("networksetup", &s(&["-setdnsservers", "USB 10/100 LAN", "Empty"]), own).unwrap();
    assert!(check("networksetup", &s(&["-setdnsservers", "Wi-Fi", "dns.example"]), own).is_err());
    assert!(check("networksetup", &s(&["-setwebproxy", "Wi-Fi", "1.2.3.4", "80"]), own).is_err());
    check("/usr/sbin/sysctl", &s(&["-w", "net.inet.ip.forwarding=1"]), own).unwrap();
    assert!(check("/usr/sbin/sysctl", &s(&["-w", "kern.securelevel=0"]), own).is_err());
    assert!(check("/bin/sh", &s(&["-c", "id"]), own).is_err());
}

/// A core and netops over a socket pair: commands are checked before they run, the
/// tunnel and the DNS socket come back as working descriptors, refusals are errors.
#[test]
fn netops_checks_runs_and_hands_over_descriptors() {
    let (core, ops) = UnixStream::pair().unwrap();
    let ran = std::sync::Arc::new(Mutex::new(Vec::<String>::new()));
    let log = ran.clone();
    let dns_calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
    let dns_log = dns_calls.clone();
    let (tunnel_end, test_end) = UnixStream::pair().unwrap();
    let tunnel = Mutex::new(Some(OwnedFd::from(tunnel_end)));
    let server = std::thread::spawn(move || {
        serve(
            ops,
            Host {
                exec: Box::new(move |program, args| {
                    log.lock().push(format!("{program} {}", args.join(" ")));
                    Ok("done".into())
                }),
                open_utun: Box::new(move |_, _, _| Ok((tunnel.lock().take().unwrap(), "utun7".into()))),
                bind_udp: Box::new(|addr| Ok(OwnedFd::from(std::net::UdpSocket::bind(SocketAddr::new(addr.ip(), 0))?))),
                journal: crate::sysnet::DnsJournal::at(
                    std::env::temp_dir().join(format!("sluice-netops-unused-{:032x}", rand::random::<u128>())).to_string_lossy(),
                ),
                tunnel_dns: Box::new(move |dns| {
                    dns_log.lock().push(dns.map(|(i, s)| format!("{i} {s:?}")));
                    Ok(())
                }),
                captive_pf: Box::new(|_| Ok(())),
            },
        )
    });
    let remote = Remote::new(core, false);
    let call = |op: Op| -> Result<(String, Option<OwnedFd>)> {
        let stream = remote.stream.lock();
        let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        send(&stream, &Request { id, op }, None)?;
        let (reply, fd): (Reply, Option<OwnedFd>) = receive(&stream)?;
        Ok((reply.result.map_err(|e| anyhow!(e))?, fd))
    };
    let route = |args: &[&str]| Op::Exec { program: "route".into(), args: s(args) };
    let dns = |interface: &str, servers: &[&str]| Op::TunnelDns { interface: interface.into(), servers: servers.iter().map(|a| a.parse().unwrap()).collect() };
    assert!(call(route(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).is_err(), "before the tunnel exists");
    assert!(call(dns("utun7", &["198.18.0.2"])).is_err(), "no DNS before the tunnel exists");
    let (name, fd) = call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).unwrap();
    assert_eq!(name, "utun7");
    let fd = fd.expect("the tunnel descriptor");
    let flags = unsafe { libc::fcntl(std::os::fd::AsRawFd::as_raw_fd(&fd), libc::F_GETFD) };
    assert_ne!(flags & libc::FD_CLOEXEC, 0, "a received descriptor is closed on exec");
    let mut received = UnixStream::from(fd);
    received.write_all(b"packet").unwrap();
    let mut buf = [0u8; 6];
    (&test_end).read_exact(&mut buf).unwrap();
    assert_eq!(&buf, b"packet", "the descriptor is the tunnel itself");
    assert!(call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).is_err(), "one tunnel per core");
    assert!(call(dns("en0", &["198.18.0.2"])).is_err(), "never on a physical interface");
    assert!(call(dns("utun7", &["10.0.0.1", "10.0.0.2", "10.0.0.3", "10.0.0.4", "10.0.0.5"])).is_err(), "at most four servers");
    call(dns("utun7", &["198.18.0.2"])).unwrap();
    call(dns("utun7", &[])).unwrap();
    assert_eq!(*dns_calls.lock(), [Some("utun7 [198.18.0.2]".to_string()), None], "refused DNS requests never ran");
    assert_eq!(call(route(&["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).unwrap().0, "done");
    assert!(call(route(&["-n", "add", "-net", "default", "10.0.0.1"])).is_err());
    assert!(call(Op::Exec { program: "/bin/sh".into(), args: s(&["-c", "id"]) }).is_err());
    let (_, socket) = call(Op::BindUdp { addr: "127.0.0.1:53".parse().unwrap() }).unwrap();
    assert!(std::net::UdpSocket::from(socket.unwrap()).local_addr().is_ok());
    assert!(call(Op::BindUdp { addr: "127.0.0.1:22".parse().unwrap() }).is_err(), "only port 53");
    assert_eq!(*ran.lock(), ["route -n add -net 0.0.0.0/1 -interface utun7"], "refused commands never ran");
    drop(remote);
    server.join().unwrap().unwrap();
}

/// A core that ends without cleaning up: netops restores DNS from the journal it keeps,
/// forwarding to its first value and the routes still added, and leaves alone what the
/// core already put back.
/// The egress-socket channel gives the kind asked for, unbound, closed on exec, and nothing
/// else; the core binds and connects it itself.
#[test]
fn netops_hands_out_plain_unbound_sockets_of_the_kind_asked() {
    let (ours, theirs) = UnixStream::pair().unwrap();
    let server = std::thread::spawn(move || serve_sockets(theirs));
    let remote = Remote::new(ours, false);
    for (v6, udp) in [(false, false), (false, true), (true, false), (true, true)] {
        let (_, fd) = exchange(&remote, |id| SocketRequest { id, v6, udp }).unwrap();
        let fd = fd.expect("a socket");
        assert_ne!(unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFD) } & libc::FD_CLOEXEC, 0);
        let socket = socket2::Socket::from(fd);
        assert_eq!(socket.r#type().unwrap(), if udp { socket2::Type::DGRAM } else { socket2::Type::STREAM });
        let local = socket.local_addr().unwrap().as_socket().unwrap();
        assert_eq!((local.is_ipv6(), local.port()), (v6, 0), "{v6} {udp}");
    }
    drop(remote);
    server.join().unwrap();
}

/// A call whose read failed before its reply began (2026-12-05: `recvmsg` gave EBADF) left
/// that reply in the channel, and every later call took the reply before its own and
/// failed, so the core had no sockets until it was restarted. Later calls read past it.
#[test]
fn a_reply_nobody_read_does_not_fail_the_calls_after_it() {
    let (ours, theirs) = UnixStream::pair().unwrap();
    let server = std::thread::spawn(move || serve_sockets(theirs));
    let remote = Remote::new(ours, false);
    for _ in 0..2 {
        let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        send(&remote.stream.lock(), &SocketRequest { id, v6: false, udp: true }, None).unwrap();
    }
    for udp in [false, true, false] {
        let (_, fd) = exchange(&remote, |id| SocketRequest { id, v6: false, udp }).unwrap();
        let socket = socket2::Socket::from(fd.expect("a socket"));
        assert_eq!(socket.r#type().unwrap(), if udp { socket2::Type::DGRAM } else { socket2::Type::STREAM }, "its own reply, not an earlier one");
    }
    drop(remote);
    server.join().unwrap();
}

/// A frame read in part, or a reply to a request not yet made, leaves no boundary to find:
/// that call and every later one fail at once (and outside tests the core stops) rather
/// than reading on into the middle of frames.
#[test]
fn a_channel_that_lost_its_framing_is_not_read_again() {
    for garbage in [
        &[0u8, 0][..],
        &serde_json::to_vec(&Reply { id: 7, result: Ok(String::new()), fd: false })
            .map(|body| {
                let mut f = (body.len() as u32).to_be_bytes().to_vec();
                f.extend(body);
                f
            })
            .unwrap(),
    ] {
        let (ours, mut theirs) = UnixStream::pair().unwrap();
        theirs.write_all(garbage).unwrap();
        if garbage.len() == 2 {
            theirs.shutdown(std::net::Shutdown::Write).unwrap();
        }
        let remote = Remote::new(ours, false);
        let first = exchange(&remote, |id| SocketRequest { id, v6: false, udp: false }).unwrap_err();
        assert!(format!("{first:#}").contains("lost its framing"), "{first:#}");
        let later = exchange(&remote, |id| SocketRequest { id, v6: false, udp: false }).unwrap_err();
        assert!(format!("{later:#}").contains("lost its framing"), "{later:#}");
        drop(theirs);
    }
}

#[test]
fn netops_puts_back_what_a_vanished_core_left() {
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-netops-undo-{:032x}", rand::random::<u128>())));
    std::fs::create_dir(&*dir).unwrap();
    let journal = dir.join("backup").to_string_lossy().into_owned();
    let (core, ops) = UnixStream::pair().unwrap();
    let ran = std::sync::Arc::new(Mutex::new(Vec::<String>::new()));
    let log = ran.clone();
    let dns_calls = std::sync::Arc::new(Mutex::new(Vec::<Option<String>>::new()));
    let dns_log = dns_calls.clone();
    let (tunnel_end, _test_end) = UnixStream::pair().unwrap();
    let tunnel = Mutex::new(Some(OwnedFd::from(tunnel_end)));
    let at = journal.clone();
    let server = std::thread::spawn(move || {
        serve(
            ops,
            Host {
                exec: Box::new(move |program, args| {
                    log.lock().push(format!("{program} {}", args.join(" ")));
                    Ok(if args.first().map(String::as_str) == Some("-n") && program.ends_with("sysctl") { "0\n".into() } else { String::new() })
                }),
                open_utun: Box::new(move |_, _, _| Ok((tunnel.lock().take().unwrap(), "utun7".into()))),
                bind_udp: Box::new(|_| bail!("unused")),
                journal: crate::sysnet::DnsJournal::at(at),
                tunnel_dns: Box::new(move |dns| {
                    dns_log.lock().push(dns.map(|(i, s)| format!("{i} {s:?}")));
                    Ok(())
                }),
                captive_pf: Box::new(|_| Ok(())),
            },
        )
    });
    let remote = Remote::new(core, false);
    let call = |op: Op| -> Result<String> {
        let stream = remote.stream.lock();
        let id = remote.next.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        send(&stream, &Request { id, op }, None)?;
        let (reply, _): (Reply, Option<OwnedFd>) = receive(&stream)?;
        reply.result.map_err(|e| anyhow!(e))
    };
    let exec = |program: &str, args: &[&str]| Op::Exec { program: program.into(), args: s(args) };
    assert!(call(Op::Journal(JournalOp::Read)).is_err(), "the journal is reached only under its lock");
    call(Op::Journal(JournalOp::Lock)).unwrap();
    call(Op::Journal(JournalOp::Lock)).unwrap();
    assert_eq!(call(Op::Journal(JournalOp::Read)).unwrap(), "null");
    assert!(call(Op::Journal(JournalOp::Write { text: "Wi-Fi\tdns.example\n".into() })).is_err(), "only addresses");
    assert!(call(Op::Journal(JournalOp::Write { text: "Wi\u{1}Fi\t192.0.2.53\n".into() })).is_err(), "no control characters");
    call(Op::Journal(JournalOp::Write { text: "Wi-Fi\t192.0.2.53\nUSB LAN\t\n".into() })).unwrap();
    assert_eq!(call(Op::Journal(JournalOp::Read)).unwrap(), serde_json::to_string(&Some("Wi-Fi\t192.0.2.53\nUSB LAN\t\n")).unwrap());
    assert_eq!(call(Op::Journal(JournalOp::Clear { generation: "another".into() })).unwrap(), "false");
    call(Op::OpenUtun { address: Ipv4Addr::new(198, 18, 0, 1), peer: Ipv4Addr::new(198, 18, 0, 2), mtu: 1500 }).unwrap();
    call(exec("route", &["-n", "add", "-net", "0.0.0.0/1", "-interface", "utun7"])).unwrap();
    call(exec("route", &["-n", "add", "-ifscope", "en0", "-net", "default", "192.168.1.1"])).unwrap();
    call(exec("route", &["-n", "add", "-inet6", "-net", "::/1", "-interface", "utun7"])).unwrap();
    call(exec("route", &["-n", "delete", "-inet6", "-net", "::/1", "-interface", "utun7"])).unwrap();
    call(exec("/usr/sbin/sysctl", &["-w", "net.inet.ip.forwarding=1"])).unwrap();
    call(exec("/usr/sbin/sysctl", &["-w", "net.inet6.ip6.forwarding=1"])).unwrap();
    call(exec("/usr/sbin/sysctl", &["-w", "net.inet6.ip6.forwarding=0"])).unwrap();
    call(Op::TunnelDns { interface: "utun7".into(), servers: vec!["198.18.0.2".parse().unwrap()] }).unwrap();
    ran.lock().clear();
    dns_calls.lock().clear();
    drop(remote);
    server.join().unwrap().unwrap();
    assert_eq!(
        *ran.lock(),
        [
            "networksetup -setdnsservers Wi-Fi 192.0.2.53",
            "networksetup -setdnsservers USB LAN Empty",
            "/usr/sbin/sysctl -w net.inet.ip.forwarding=0",
            "route -n delete -ifscope en0 -net default",
            "route -n delete -net 0.0.0.0/1",
        ]
    );
    assert!(!std::path::Path::new(&journal).exists(), "a restored journal is removed");
    assert_eq!(*dns_calls.lock(), [None], "the tunnel's DNS a vanished core left is removed");
}

#[test]
fn routes_are_keyed_by_family_scope_and_destination() {
    let added = s(&["-n", "add", "-inet", "-ifscope", "en0", "-net", "default", "10.0.0.1"]);
    let (verb, key) = RouteKey::parse(&added).unwrap();
    assert_eq!(verb, "add");
    assert_eq!(key.delete(), s(&["-n", "delete", "-ifscope", "en0", "-net", "default"]));
    let (_, plain) = RouteKey::parse(&s(&["-n", "delete", "-ifscope", "en0", "-net", "default"])).unwrap();
    assert_eq!(key, plain, "-inet is the default family");
}

/// A root-started core takes the profile's owner, so only the profile itself may decide it:
/// a symlink or a hard link could present someone else's (or a root-owned) file.
#[test]
fn the_profile_owner_comes_only_from_the_profile_itself() {
    use std::os::unix::fs::MetadataExt;
    let dir = crate::util::TestPath::new(std::env::temp_dir().join(format!("sluice-owner-{}", rand::random::<u64>())));
    std::fs::create_dir_all(&*dir).unwrap();
    let profile = dir.join("p.conf");
    std::fs::write(&profile, "[Rule]\nFINAL,DIRECT\n").unwrap();
    let own = std::fs::metadata(&profile).unwrap().uid();
    assert_eq!(profile_owner(&profile).unwrap(), own);

    let link = dir.join("link.conf");
    std::os::unix::fs::symlink(&profile, &link).unwrap();
    assert!(format!("{:#}", profile_owner(&link).unwrap_err()).contains("not a regular file"));

    let hard = dir.join("hard.conf");
    std::fs::hard_link(&profile, &hard).unwrap();
    for path in [&profile, &hard] {
        assert!(format!("{:#}", profile_owner(path).unwrap_err()).contains("has 2 links"));
    }
    std::fs::remove_file(&hard).unwrap();
    assert_eq!(profile_owner(&profile).unwrap(), own, "one link again");

    assert!(format!("{:#}", profile_owner(&dir).unwrap_err()).contains("not a regular file"));
    assert!(format!("{:#}", profile_owner(&dir.join("missing.conf")).unwrap_err()).contains("read "));
}
