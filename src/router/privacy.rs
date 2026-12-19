//! One owner for transport capability, guarded datagram setup and API explanations.
use super::*;

impl Router {
    #[cfg(test)]
    pub(crate) fn set_guard_https_probe(&mut self, probe: crate::dns::https::Probe) {
        self.guard.https_probe = Some(probe);
    }
    #[cfg(test)]
    pub(crate) fn set_guard_datagram_probe(&mut self, probe: crate::guard::udp::Probe) {
        self.guard.datagram_probe = Some(probe);
    }

    /// Static protocol/configuration support, not a claim that a server or UDP exit works.
    pub fn udp_capability(&self, node: &str, port: u16) -> &'static str {
        match self.outbounds.get(node) {
            Some(Outbound::Upstream(up)) if !up.supports_udp() => return "unsupported",
            Some(Outbound::Ssh(_)) => return "unsupported",
            _ => {}
        }
        if self.udp_disabled.contains(node) {
            return "disabled";
        }
        if port == 443 && self.node_egress.get(node).is_some_and(|(_, block)| *block) {
            return "quic_blocked";
        }
        match self.outbounds.get(node) {
            Some(Outbound::Upstream(up)) if !up.supports_udp() => "unsupported",
            Some(Outbound::Ssh(_)) => "unsupported",
            Some(Outbound::Reject) => "rejected",
            None => "unknown",
            Some(Outbound::Relay) => match self.relay_nodes(node, &mut Vec::new()) {
                Ok(nodes) => self.udp_chain_capability(&nodes, port),
                Err(_) => "unsupported",
            },
            _ => "supported",
        }
    }

    pub(super) fn udp_chain_capability(&self, nodes: &[String], port: u16) -> &'static str {
        let Some((last, prefix)) = nodes.split_last() else {
            return "unsupported";
        };
        let result = self.udp_capability(last, port);
        if result != "supported" || prefix.is_empty() {
            return result;
        }
        if prefix.iter().any(|node| self.udp_explicitly_disabled.contains(node)) {
            return "disabled";
        }
        let datagrams = match &self.outbounds[last] {
            Outbound::Upstream(_)
            | Outbound::Shadowsocks(_)
            | Outbound::Ssr(_)
            | Outbound::Tuic(_)
            | Outbound::Juicity(_)
            | Outbound::WireGuard(_)
            | Outbound::Hysteria(_)
            | Outbound::Hysteria2(_) => true,
            Outbound::Masque(node) => node.requires_udp(),
            Outbound::TrustTunnel(node) => node.requires_udp(),
            Outbound::Mux(node) => node.udp_requires_datagrams(),
            _ => false,
        };
        if datagrams {
            let endpoint = self.proxy_targets.get(last).map_or(0, |t| t.port);
            self.udp_chain_capability(prefix, endpoint)
        } else {
            "supported"
        }
    }

    pub(super) fn require_udp_capability(&self, capability: &str, name: &str) -> Result<()> {
        match capability {
            "supported" => Ok(()),
            "disabled" => bail!("UDP disabled for outbound {name:?}"),
            "quic_blocked" => bail!("QUIC blocked for outbound {name:?} (block-quic=true): the client falls back to TCP"),
            code => bail!("UDP transport {code} for outbound {name:?}"),
        }
    }

    /// Both ECH wire queries and family-pinned address resolution use one remote DNS
    /// path. Resolver addresses follow the guarded exit family, even when this Mac's
    /// physical network has no IPv6. No system-resolver or DIRECT fallback exists here.
    pub(crate) async fn remote_dns(&self, node: &str, family: crate::guard::ExitFamily, query: &str, wire: bool) -> Result<bytes::Bytes> {
        if !self.is_proxy(node) {
            bail!("guarded DNS requires a proxy node");
        }
        let mut last = anyhow!("no encrypted DNS answer");
        for (index, (v4, v6, host)) in
            [("8.8.8.8", "2001:4860:4860::8888", "dns.google"), ("1.1.1.1", "2606:4700:4700::1111", "cloudflare-dns.com")].iter().enumerate()
        {
            let address = if family == crate::guard::ExitFamily::V6 { v6 } else { v4 };
            let path = format!("{}?{query}", if !wire && index == 0 { "/resolve" } else { "/dns-query" });
            let accept = if wire {
                "application/dns-message"
            } else if index == 0 {
                "application/json"
            } else {
                "application/dns-json"
            };
            let target = Target::new(address, 443);
            let request = crate::ip_info::fetch_accepting(self, node, &target, host, &path, accept);
            let request = async {
                if family == crate::guard::ExitFamily::V6 {
                    REMOTE_V6.scope(true, request).await
                } else {
                    request.await
                }
            };
            match tokio::time::timeout(Duration::from_secs(3), request).await {
                Ok(Ok(body)) => {
                    self.dns().record_remote_dns();
                    return Ok(body);
                }
                Ok(Err(error)) => last = error,
                Err(_) => last = anyhow!("guarded DNS query timed out"),
            }
        }
        Err(last)
    }

    /// Attach explanations to the existing authenticated snapshot. Old consumers ignore
    /// new fields, and neither UI nor scripts need their own node/protocol decision table.
    pub fn guard_status_json(&self) -> String {
        let mut value: serde_json::Value = serde_json::from_str(&self.guard.status_json(&|p| self.guard_policy_nodes(p))).unwrap();
        value["ech"] = self.guard.config.ech.into();
        value["privacy"] = serde_json::json!({
            "ech": if self.guard.config.ech && self.guard.config.local_dns { "proxy_https" } else if self.guard.config.local_dns { "local_only" } else { "resolver" },
            "browser_state": "browser_managed", "tcp_fingerprint": "outbound_managed", "latency": "path_dependent",
            "udp_exit_check": "independent", "ech_requires_fake_dns": true
        });
        if let Some(guards) = value["guards"].as_array_mut() {
            for (index, entry) in guards.iter_mut().enumerate() {
                let def = &self.guard.config.defs[index];
                entry["udp_mode"] = (if def.quic_only {
                    "quic"
                } else if def.udp {
                    "allow"
                } else {
                    "block"
                })
                .into();
                if let Some(nodes) = entry["nodes"].as_array_mut() {
                    for node in nodes {
                        let name = node["node"].as_str().unwrap_or("").to_string();
                        node["udp_capability"] = self.udp_capability(&name, 443).into();
                        node["udp_exit"] = self.guard.datagram_status(index, &name);
                    }
                }
            }
        }
        value.to_string()
    }

    /// Pin every guarded UDP destination, including later packets, to the measured
    /// exit's family through that same node. Never ask the physical resolver.
    async fn guarded_udp_target(&self, node: &str, target: &Target, family: crate::guard::ExitFamily) -> Result<Target> {
        self.refuse_fake_dial(node, target)?;
        match &target.host {
            Host::Domain(name) => Ok(Target { host: Host::Ip(crate::guard::resolve_through(self, node, name, family).await?), port: target.port }),
            Host::Ip(ip) if !family.admits(ip) => bail!("guarded UDP address does not match its exit family"),
            _ => Ok(target.clone()),
        }
    }

    async fn forward_guarded_datagram(
        &self,
        index: usize,
        node: &str,
        packet: crate::udp::Packet,
        network: &tokio::sync::mpsc::Sender<crate::udp::Packet>,
        client: &tokio::sync::mpsc::Sender<crate::udp::Packet>,
        association: (u64, crate::guard::ExitFamily),
    ) -> Result<()> {
        tokio::select! {
            biased;
            _ = client.closed() => bail!("UDP client closed"),
            result = async {
                self.guard.ensure_datagram(self,index,node).await?;
                let permit = self.guard.datagram_permit(index,node).ok_or_else(||anyhow!("UDP exit permission expired"))?;
                if (permit.epoch,permit.family) != association { bail!("UDP association network, relay or exit family changed"); }
                self.require_udp_capability(self.udp_capability(node,packet.addr.port),node)?;
                let addr = self.guarded_udp_target(node,&packet.addr,permit.family).await?;
                let slot = network.reserve().await.map_err(|_|anyhow!("UDP transport closed"))?;
                self.guard.with_datagram_permit(index,node,permit,|| {
                    if client.is_closed() { bail!("UDP client closed before transport handoff"); }
                    slot.send(crate::udp::Packet {addr,data:packet.data});
                    Ok(())
                })?
            } => result,
        }
    }

    /// All local-client UDP inbounds must use this; open_udp is the raw transport used
    /// by probes and relay hops. Each returned association belongs to exactly one guard.
    pub async fn open_udp_decided(self: &Arc<Self>, decision: &Decision, first: &Target) -> Result<crate::udp::UdpPipe> {
        *decision.traffic.failure_stage.lock() = self.failure_stage(&decision.outbound);
        let result = crate::dns::privacy::using(
            self.dns(),
            crate::dns::privacy::Cause::new("rule", format!("{},{}", decision.rule, decision.policy)),
            Box::pin(self.open_udp_decided_inner(decision, first)),
        )
        .await;
        // A UDP pipe can defer its handshake until the first datagram: no invented timing.
        match &result {
            Ok(_) => self.record_connection_quality(&decision.outbound, None, decision.traffic.clone()),
            Err(error) => self.record_quality_failure(&decision.outbound, error),
        }
        if decision.outbound == "REJECT" {
            decision.traffic.end();
        } else if let Err(error) = &result {
            decision.traffic.fail(error, crate::connection_failure::Code::Handshake);
        }
        result
    }

    async fn open_udp_decided_inner(self: &Arc<Self>, decision: &Decision, first: &Target) -> Result<crate::udp::UdpPipe> {
        let Some(index) = decision.guard else {
            return self.open_udp(&decision.outbound, first).await;
        };
        let node = &decision.outbound;
        let def = &self.guard.config.defs[index];
        if !def.udp || !self.is_proxy(node) {
            bail!("guarded UDP is not permitted");
        }
        let capability = self.udp_capability(node, first.port);
        if capability != "supported" {
            bail!("guarded UDP transport: {capability}");
        }
        match self.guard.ensure_datagram(self, index, node).await {
            Ok(_) => (),
            Err(error) => {
                self.guard.record_block(index, first, Some(node), &format!("{error:#}"), None, "UDP");
                return Err(error);
            }
        };
        let permit = self.guard.datagram_permit(index, node).ok_or_else(|| anyhow!("UDP exit permission expired"))?;
        let target = self.guarded_udp_target(node, first, permit.family).await?;
        let mut network = self.open_udp(node, &target).await?;
        self.guard.with_datagram_permit(index, node, permit, || ())?;
        let association = (permit.epoch, permit.family);
        let router = self.clone();
        let node = node.clone();
        let quic_only = def.quic_only;
        let (client, mut side) = crate::udp::pipe_pair();
        tokio::spawn(async move {
            let mut first = true;
            loop {
                tokio::select! {
                    _ = side.tx.closed() => break,
                    packet = side.rx.recv() => {
                        let Some(packet) = packet else { break; };
                        if !datagram_permitted(quic_only, &packet.addr, &packet.data, first) { break; }
                        if router.forward_guarded_datagram(index,&node,packet,&network.tx,&side.tx,association).await.is_err() { break; }
                        first = false;
                    },
                    reply = network.rx.recv() => match reply {
                        Some(reply) => if side.tx.send(reply).await.is_err() { break; },
                        None => break,
                    },
                }
            }
        });
        Ok(client)
    }
}

fn datagram_permitted(quic_only: bool, target: &Target, data: &[u8], first: bool) -> bool {
    if !quic_only {
        return true;
    }
    if target.port != 443 || crate::guard::is_stun_request(data) {
        return false;
    }
    if first {
        crate::mitm::quic_sni::is_initial(data)
    } else {
        data.first().is_some_and(|byte| byte & 0x40 != 0)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn capabilities_describe_the_actual_outbound_and_chain() {
        let config=crate::config::Config::parse("[Proxy]\nH=http,127.0.0.1,1\nS=socks5,127.0.0.1,2\nT=trojan,127.0.0.1,3,password=x\n[Proxy Group]\nStream=relay,H,T\nDatagram=relay,H,S\n[Rule]\nFINAL,H\n").unwrap();
        let router = Router::new(&config).unwrap();
        assert_eq!(router.udp_capability("H", 443), "unsupported");
        assert_eq!(router.udp_capability("S", 443), "supported");
        assert_eq!(router.udp_capability("Stream", 443), "supported");
        assert_eq!(router.udp_capability("Datagram", 443), "unsupported");
        let status: serde_json::Value = serde_json::from_str(&router.guard_status_json()).unwrap();
        assert_eq!(status["privacy"]["udp_exit_check"], "independent");
    }
    #[test]
    fn quic_permission_is_not_an_unrestricted_udp_permission() {
        let target = Target::new("service.example", 443);
        assert!(!datagram_permitted(true, &target, b"not QUIC", true));
        let (_, stun) = crate::guard::udp::request();
        assert!(!datagram_permitted(true, &target, &stun, false));
        assert!(!datagram_permitted(true, &Target::new("service.example", 53), &[0x40, 1], false));
        assert!(datagram_permitted(true, &target, &[0x40, 1], false));
        assert!(datagram_permitted(false, &target, &stun, true));
    }
    #[tokio::test]
    async fn queued_guarded_datagrams_recheck_revocation_and_client_closure() {
        for transition in ["unchanged", "tcp", "network", "relay", "udp-renewed", "tcp-renewed", "stale", "close"] {
            let config=Config::parse("[Proxy]\nP=socks5,127.0.0.1,1\n[Egress Guard]\ns=ips=203.0.113.0/24,mode=route,policy=P,expect-ip=198.51.100.9,udp=allow\n[Rule]\nFINAL,DIRECT\n").unwrap();
            let mut router = Router::new(&config).unwrap();
            router
                .set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.8" } else { "198.51.100.9" }.parse().unwrap()) })));
            router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.9".parse().unwrap(); 3])));
            router.guard.ensure_datagram(&router, 0, "P").await.unwrap();
            let (network, mut received) = tokio::sync::mpsc::channel(1);
            let (client, receiver) = tokio::sync::mpsc::channel(1);
            let packet = || crate::udp::Packet { addr: Target::new("203.0.113.2", 443), data: vec![7] };
            let epoch = router.guard.network_epoch();
            if transition == "unchanged" {
                assert!(
                    router.forward_guarded_datagram(0, "P", packet(), &network, &client, (epoch, crate::guard::ExitFamily::V6)).await.is_err(),
                    "a transport cannot change its pinned exit family"
                );
                assert!(received.try_recv().is_err());
            }
            network.send(packet()).await.unwrap(); // occupy the actual transport queue
            let work = router.forward_guarded_datagram(0, "P", packet(), &network, &client, (epoch, crate::guard::ExitFamily::V4));
            tokio::pin!(work);
            // Prior checks are cached and this target is an IP: the first poll reaches
            // the full queue deterministically, without scheduler/timer assumptions.
            std::future::poll_fn(|cx| {
                assert!(std::future::Future::poll(work.as_mut(), cx).is_pending());
                std::task::Poll::Ready(())
            })
            .await;
            match transition {
                "unchanged" => (),
                "tcp" => router.guard.record_exit_for_test(0, "P", crate::guard::State::Mismatch),
                "network" => router.guard.invalidate_all(),
                "relay" => router.guard.invalidate_nodes(&|node| node == "P"),
                "udp-renewed" => {
                    router.guard.recheck_datagram(&router, 0, "P").await.unwrap();
                }
                "tcp-renewed" => router.guard.record_exit_ips_for_test(0, "P", &["198.51.100.9"]),
                "stale" => router.guard.mark_stale(0, "P"),
                _ => {
                    drop(receiver);
                    assert!(
                        tokio::time::timeout(Duration::from_secs(1), &mut work).await.unwrap().is_err(),
                        "closed client still waited for transport capacity"
                    );
                    received.recv().await.unwrap();
                    assert!(received.try_recv().is_err());
                    continue;
                }
            }
            received.recv().await.unwrap(); // resume the wait after revoking permission
            let result = tokio::time::timeout(Duration::from_secs(1), &mut work).await.unwrap();
            if transition == "unchanged" {
                result.unwrap();
                assert_eq!(received.try_recv().unwrap().data, vec![7]);
            } else {
                assert!(result.is_err(), "{transition} allowed a late packet");
                assert!(received.try_recv().is_err(), "{transition} forwarded a revoked packet");
            }
        }
    }

    #[tokio::test]
    async fn guarded_udp_setup_cannot_return_an_old_network_association() {
        use tokio::io::{AsyncReadExt, AsyncWriteExt};
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let (started, ready) = tokio::sync::oneshot::channel();
        let (release, released) = tokio::sync::oneshot::channel();
        let peer = tokio::spawn(async move {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut hello = [0; 3];
            wire.read_exact(&mut hello).await.unwrap();
            wire.write_all(&[5, 0]).await.unwrap();
            let mut request = [0; 10];
            wire.read_exact(&mut request).await.unwrap();
            assert_eq!(&request[..4], &[5, 3, 0, 1]);
            started.send(()).unwrap();
            released.await.unwrap();
            wire.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0x30, 0x39]).await.unwrap();
            let ended = tokio::time::timeout(Duration::from_secs(2), wire.read_u8()).await;
            assert!(ended.unwrap().is_err(), "old SOCKS association remained alive");
        });
        let config=Config::parse(&format!("[Proxy]\nP=socks5,127.0.0.1,{port}\n[Egress Guard]\ns=ips=203.0.113.0/24,mode=route,policy=P,expect-ip=198.51.100.9,udp=allow\n[Rule]\nFINAL,DIRECT\n")).unwrap();
        let mut router = Router::new(&config).unwrap();
        router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.8" } else { "198.51.100.9" }.parse().unwrap()) })));
        router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.9".parse().unwrap(); 3])));
        let router = Arc::new(router);
        let target = Target::new("203.0.113.2", 443);
        let decision = router.route_udp_decision_with(&target, &ConnInfo::new(crate::rule::Proto::Udp, None, None, 0)).await.unwrap().unwrap();
        let opening = router.open_udp_decided(&decision, &target);
        tokio::pin!(opening);
        tokio::select! {
            result=&mut opening=>panic!("setup finished before reference replied: {}",result.is_ok()),
            _=ready=>(),
        }
        router.guard.invalidate_all();
        release.send(()).unwrap();
        assert!(tokio::time::timeout(Duration::from_secs(2), &mut opening).await.unwrap().is_err());
        peer.await.unwrap();
    }
}
