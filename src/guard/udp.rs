//! UDP has its own egress address. A successful TCP probe cannot authorize it.
use super::*;
use crate::udp::{Packet, UdpPipe};

#[cfg(test)]
pub(crate) type Probe = Arc<dyn Fn(&str, ExitFamily) -> Result<Vec<IpAddr>> + Send + Sync>;

/// A revocable observation, kept inside the core. It authorizes a synchronous
/// handoff only while the same network and TCP/UDP evidence still hold.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) struct DatagramPermit {
    pub family: ExitFamily,
    pub epoch: u64,
    tcp_checked: Instant,
    udp_checked: Instant,
}

#[derive(Clone)]
pub(crate) struct DatagramExit {
    pub state: State,
    pub ips: Vec<IpAddr>,
    pub tcp_ips: Vec<IpAddr>,
    pub error: Option<String>,
    checked: Instant,
    asleep: Duration,
}
impl DatagramExit {
    fn age(&self) -> Duration {
        self.checked.elapsed() + crate::netstate::asleep_so_far().saturating_sub(self.asleep)
    }
}

pub(crate) fn request() -> ([u8; 12], Vec<u8>) {
    let id: [u8; 12] = rand::random();
    let mut wire = vec![0, 1, 0, 0, 0x21, 0x12, 0xa4, 0x42];
    wire.extend_from_slice(&id);
    (id, wire)
}

/// RFC 8489: accept only this transaction's success, from the exact contacted peer.
/// MAPPED-ADDRESS is deliberately insufficient; modern binding replies use XOR-MAPPED.
pub(crate) fn mapped(wire: &[u8], id: &[u8; 12]) -> Option<IpAddr> {
    if wire.len() < 20 || wire[..2] != [1, 1] || wire[4..8] != [0x21, 0x12, 0xa4, 0x42] || &wire[8..20] != id {
        return None;
    }
    let length = u16::from_be_bytes([wire[2], wire[3]]) as usize;
    if !length.is_multiple_of(4) || length + 20 != wire.len() {
        return None;
    }
    let mut pos = 20;
    let mut found = None;
    while pos < wire.len() {
        let header = wire.get(pos..pos + 4)?;
        let kind = u16::from_be_bytes([header[0], header[1]]);
        let len = u16::from_be_bytes([header[2], header[3]]) as usize;
        let value = wire.get(pos + 4..pos + 4 + len)?;
        if kind == 0x0020 {
            if found.is_some() || value.first() != Some(&0) {
                return None;
            }
            let ip = match (value.get(1)?, len) {
                (1, 8) => IpAddr::V4(std::net::Ipv4Addr::new(value[4] ^ 0x21, value[5] ^ 0x12, value[6] ^ 0xa4, value[7] ^ 0x42)),
                (2, 20) => {
                    let mut address = [0u8; 16];
                    let mut mask = [0u8; 16];
                    mask[..4].copy_from_slice(&[0x21, 0x12, 0xa4, 0x42]);
                    mask[4..].copy_from_slice(id);
                    for i in 0..16 {
                        address[i] = value[i + 4] ^ mask[i];
                    }
                    IpAddr::V6(std::net::Ipv6Addr::from(address))
                }
                _ => return None,
            };
            if ip.is_unspecified() || ip.is_multicast() || ip.is_loopback() {
                return None;
            }
            found = Some(ip);
        }
        pos += 4 + len.div_ceil(4) * 4;
        if pos > wire.len() {
            return None;
        }
    }
    found
}

pub(crate) async fn binding(pipe: &mut UdpPipe, target: &Target) -> Result<IpAddr> {
    let (id, data) = request();
    pipe.tx.send(Packet { addr: target.clone(), data }).await.map_err(|_| anyhow!("UDP probe channel closed"))?;
    tokio::time::timeout(Duration::from_secs(2), async {
        while let Some(reply) = pipe.rx.recv().await {
            if reply.addr.host == target.host && reply.addr.port == target.port {
                if let Some(ip) = mapped(&reply.data, &id) {
                    return Ok(ip);
                }
            }
        }
        bail!("UDP probe ended without a valid binding response")
    })
    .await
    .map_err(|_| anyhow!("UDP binding probe timed out"))?
}

impl Guard {
    pub(crate) fn network_epoch(&self) -> u64 {
        *self.network_epoch.lock()
    }
    pub(crate) fn network_generation(&self) -> parking_lot::MutexGuard<'_, u64> {
        self.network_epoch.lock()
    }

    pub(crate) fn datagram_status(&self, index: usize, node: &str) -> serde_json::Value {
        let entries = self.datagrams.lock();
        let Some(exit) = entries.get(&(index, node.to_string())) else {
            let checking = self.datagram_locks.lock().get(&(index, node.to_string())).is_some_and(|lock| lock.try_lock().is_err());
            return serde_json::json!({"state": if checking {"checking"} else {"unchecked"}});
        };
        let valid = exit.age() < self.config.recheck && self.allows(index, node) && self.exit(index, node).is_some_and(|tcp| tcp.ips == exit.tcp_ips);
        serde_json::json!({"state": if valid {exit.state.name()} else {"expired"}, "ips": exit.ips,
            "error": exit.error, "age_ms": exit.age().as_millis() as u64})
    }

    pub(super) fn datagram_is_fresh(&self, exit: &DatagramExit) -> bool {
        exit.state == State::Verified && exit.age() < self.config.recheck
    }

    fn datagram_proof(&self, index: usize, node: &str, epoch: u64) -> Option<DatagramPermit> {
        let tcp = self.exit(index, node)?;
        if tcp.state != State::Verified || tcp.age() >= self.config.recheck {
            return None;
        }
        let cache = self.datagrams.lock();
        let exit = cache.get(&(index, node.to_string()))?;
        if !self.datagram_is_fresh(exit) || tcp.ips != exit.tcp_ips {
            return None;
        }
        let family = match self.config.defs[index].family {
            ExitFamily::Any if tcp.ips.first().is_some_and(IpAddr::is_ipv6) => ExitFamily::V6,
            ExitFamily::Any => ExitFamily::V4,
            family => family,
        };
        Some(DatagramPermit { epoch, family, tcp_checked: tcp.checked, udp_checked: exit.checked })
    }

    pub(crate) fn datagram_permit(&self, index: usize, node: &str) -> Option<DatagramPermit> {
        let epoch = self.network_generation();
        self.datagram_proof(index, node, *epoch)
    }

    pub(crate) fn with_datagram_permit<T>(&self, index: usize, node: &str, expected: DatagramPermit, action: impl FnOnce() -> T) -> Result<T> {
        // record(), invalidation and UDP publication take this same lock. There must
        // be no await between this check and the handoff to the transport queue.
        let epoch = self.network_generation();
        if self.datagram_proof(index, node, *epoch) != Some(expected) {
            bail!("UDP exit permission changed before transport handoff");
        }
        Ok(action())
    }

    fn datagram_family(&self, index: usize, node: &str) -> Option<ExitFamily> {
        self.datagram_permit(index, node).map(|permit| permit.family)
    }

    pub(crate) fn datagram_allows(&self, index: usize, node: &str, target: &str) -> bool {
        let def = &self.config.defs[index];
        def.udp && (!def.quic_only || split_target(target).1 == 443) && self.datagram_family(index, node).is_some()
    }

    /// Background renewal starts at half-life. Foreground packets keep using a still
    /// fresh measurement while renewal runs, rather than queuing behind network probes.
    pub(crate) async fn refresh_datagram(&self, router: &crate::router::Router, index: usize, node: &str) {
        let due = self
            .datagrams
            .lock()
            .get(&(index, node.to_string()))
            .is_none_or(|exit| exit.age() >= if exit.state == State::Verified { self.config.recheck / 2 } else { Duration::from_secs(5) });
        if due {
            let _ = self.check_datagram(router, index, node, true).await;
        }
    }

    async fn measure_datagram(&self, router: &crate::router::Router, node: &str, family: ExitFamily) -> Result<Vec<IpAddr>> {
        #[cfg(test)]
        if let Some(probe) = &self.datagram_probe {
            return probe(node, family);
        }
        // https://developers.cloudflare.com/realtime/turn/#service-address-and-ports
        let ip = resolve_through(router, node, "stun.cloudflare.com", family).await?;
        let target = Target { host: Host::Ip(ip), port: 3478 };
        futures_util::future::try_join_all((0..3).map(|_| async {
            let mut pipe = router.open_udp(node, &target).await?;
            binding(&mut pipe, &target).await
        }))
        .await
    }

    /// Both protocol permission and static UDP capability are checked by Router before this.
    pub(crate) async fn ensure_datagram(&self, router: &crate::router::Router, index: usize, node: &str) -> Result<ExitFamily> {
        if let Some(family) = self.datagram_family(index, node) {
            return Ok(family);
        }
        self.check_datagram(router, index, node, false).await
    }

    pub(crate) async fn recheck_datagram(&self, router: &crate::router::Router, index: usize, node: &str) -> Result<ExitFamily> {
        self.check_datagram(router, index, node, true).await
    }

    async fn check_datagram(&self, router: &crate::router::Router, index: usize, node: &str, force: bool) -> Result<ExitFamily> {
        let lock = self.datagram_locks.lock().entry((index, node.to_string())).or_default().clone();
        let _held = lock.lock().await;
        if !self.allows(index, node) {
            self.verify(router, index, node).await;
        }
        let epoch = self.network_epoch();
        let tcp = self.exit(index, node).filter(|_| self.allows(index, node)).ok_or_else(|| anyhow!("UDP requires a fresh verified TCP exit"))?;
        let family = match self.config.defs[index].family {
            ExitFamily::Any => {
                if tcp.ips.first().is_some_and(IpAddr::is_ipv6) {
                    ExitFamily::V6
                } else {
                    ExitFamily::V4
                }
            }
            family => family,
        };
        {
            let cache = self.datagrams.lock();
            if let Some(exit) = cache
                .get(&(index, node.to_string()))
                .filter(|e| !force && e.tcp_ips == tcp.ips && e.age() < if e.state == State::Verified { self.config.recheck } else { Duration::from_secs(5) })
            {
                if exit.state == State::Verified {
                    return Ok(family);
                }
                bail!("UDP exit {}: {}", exit.state.name(), exit.error.as_deref().unwrap_or("exit differs from TCP"));
            }
        }
        // Resolved through this same node, never via the user's DNS. Every sample uses
        // a new association so rotating or TCP/UDP-split egresses cannot pass on one sample.
        let network = crate::netstate::Attempt::begin();
        let result = tokio::time::timeout(Duration::from_secs(7), self.measure_datagram(router, node, family))
            .await
            .map_err(|_| anyhow!("UDP exit check timed out"))
            .and_then(|r| r);
        let (state, ips, error) = match result {
            Ok(samples) => {
                let values = samples.iter().copied().map(Ok).collect::<Vec<_>>();
                let (state, ips, error) = judge(&self.config.defs[index], &values, &self.known_real());
                if state == State::Verified && samples.iter().any(|ip| !tcp.ips.contains(ip)) {
                    (State::Mismatch, ips, Some("UDP and TCP have different exit addresses".into()))
                } else {
                    (state, ips, error)
                }
            }
            Err(error) => (State::Failed, Vec::new(), Some(crate::diag::redact(&format!("{error:#}")))),
        };
        if state == State::Failed && network.disrupted() {
            bail!("network is not ready for UDP exit verification");
        }
        let current = self.network_generation();
        if *current != epoch || !self.allows(index, node) || self.exit(index, node).is_none_or(|now| now.ips != tcp.ips) {
            bail!("verified exit changed during UDP check");
        }
        self.datagrams.lock().insert(
            (index, node.to_string()),
            DatagramExit { state, ips, tcp_ips: tcp.ips, error: error.clone(), checked: Instant::now(), asleep: crate::netstate::asleep_so_far() },
        );
        if state != State::Verified {
            bail!("UDP exit {}: {}", state.name(), error.unwrap_or_else(|| "exit not allowed".into()));
        }
        Ok(family)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    fn reply(id: &[u8; 12], ip: IpAddr) -> Vec<u8> {
        let (_, mut wire) = request();
        wire[..2].copy_from_slice(&[1, 1]);
        wire[8..20].copy_from_slice(id);
        let mut value = vec![0, if ip.is_ipv4() { 1 } else { 2 }, 0, 1];
        let mut mask = [0x21, 0x12, 0xa4, 0x42].to_vec();
        mask.extend_from_slice(id);
        let address = match ip {
            IpAddr::V4(ip) => ip.octets().to_vec(),
            IpAddr::V6(ip) => ip.octets().to_vec(),
        };
        value.extend(address.iter().zip(mask).map(|(a, m)| a ^ m));
        wire.extend_from_slice(&[0, 0x20]);
        wire.extend_from_slice(&(value.len() as u16).to_be_bytes());
        wire.extend(value);
        let len = (wire.len() - 20) as u16;
        wire[2..4].copy_from_slice(&len.to_be_bytes());
        wire
    }
    #[test]
    fn stun_requires_the_right_transaction_and_bounded_xor_address() {
        let id = [7; 12];
        for ip in ["203.0.113.9", "2001:db8::9"] {
            let ip: IpAddr = ip.parse().unwrap();
            let wire = reply(&id, ip);
            assert_eq!(mapped(&wire, &id), Some(ip));
            assert_eq!(mapped(&wire, &[8; 12]), None);
            for end in 0..wire.len() {
                assert_eq!(mapped(&wire[..end], &id), None);
            }
        }
        assert_eq!(mapped(&reply(&id, "127.0.0.1".parse().unwrap()), &id), None);
    }
    #[tokio::test]
    async fn expired_udp_evidence_cannot_commit_an_earlier_permit() {
        let config = crate::config::Config::parse(
            "[Proxy]\nP=socks5,127.0.0.1,1\n[Egress Guard]\ns=domains=service.example,policy=P,expect-ip=198.51.100.9,udp=allow\n[Rule]\nFINAL,P\n",
        )
        .unwrap();
        let mut router = crate::router::Router::new(&config).unwrap();
        router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.8" } else { "198.51.100.9" }.parse().unwrap()) })));
        router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.9".parse().unwrap(); 3])));
        let guard = router.guard();
        guard.ensure_datagram(&router, 0, "P").await.unwrap();
        let permit = guard.datagram_permit(0, "P").unwrap();
        guard.with_datagram_permit(0, "P", permit, || ()).unwrap();
        guard.datagrams.lock().get_mut(&(0, "P".to_string())).unwrap().checked = Instant::now() - guard.config.recheck;
        let committed = std::sync::atomic::AtomicBool::new(false);
        assert!(guard.with_datagram_permit(0, "P", permit, || committed.store(true, std::sync::atomic::Ordering::SeqCst)).is_err());
        assert!(!committed.load(std::sync::atomic::Ordering::SeqCst));
    }

    #[tokio::test]
    async fn renewal_never_stalls_packets_with_a_fresh_verified_exit() {
        let config = crate::config::Config::parse(
            "[Proxy]\nP=socks5,127.0.0.1,1\n[Egress Guard]\ns=domains=service.example,policy=P,expect-ip=198.51.100.9,udp=quic\n[Rule]\nFINAL,P\n",
        )
        .unwrap();
        let mut router = crate::router::Router::new(&config).unwrap();
        router.set_guard_probe(Arc::new(|node, _| Box::pin(async move { Ok(if node == "DIRECT" { "192.0.2.8" } else { "198.51.100.9" }.parse().unwrap()) })));
        router.set_guard_datagram_probe(Arc::new(|_, _| Ok(vec!["198.51.100.9".parse().unwrap(); 3])));
        let guard = router.guard();
        guard.ensure_datagram(&router, 0, "P").await.unwrap();
        let key = (0, "P".to_string());
        guard.datagrams.lock().get_mut(&key).unwrap().checked = Instant::now() - guard.config.recheck / 2 - Duration::from_secs(1);
        let lock = guard.datagram_locks.lock()[&key].clone();
        let held = lock.lock().await;
        assert!(tokio::time::timeout(Duration::from_millis(10), guard.refresh_datagram(&router, 0, "P")).await.is_err());
        assert_eq!(tokio::time::timeout(Duration::from_millis(100), guard.ensure_datagram(&router, 0, "P")).await.unwrap().unwrap(), ExitFamily::V4);
        guard.datagrams.lock().get_mut(&key).unwrap().checked = Instant::now() - guard.config.recheck;
        assert!(!guard.datagram_allows(0, "P", "service.example:443"));
        drop(held);
    }

    #[tokio::test]
    async fn unrelated_packets_do_not_authorize_an_exit() {
        let target = Target::new("203.0.113.2", 3478);
        let expected = target.clone();
        let (mut client, mut peer) = crate::udp::pipe_pair();
        tokio::spawn(async move {
            let packet = peer.rx.recv().await.unwrap();
            let id: [u8; 12] = packet.data[8..20].try_into().unwrap();
            let data = reply(&id, "203.0.113.9".parse().unwrap());
            peer.tx.send(Packet { addr: Target::new("203.0.113.3", 3478), data: data.clone() }).await.unwrap();
            peer.tx.send(Packet { addr: expected, data }).await.unwrap();
        });
        assert_eq!(binding(&mut client, &target).await.unwrap(), "203.0.113.9".parse::<IpAddr>().unwrap());
    }
}
