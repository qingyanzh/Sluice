//! Opens connections and UDP through an outbound.

use super::*;

impl Router {
    /// Opens a UDP association through `outbound`; `first` is where its first packet goes.
    pub async fn open_udp(&self, outbound: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        crate::dns::privacy::using(self.dns(), crate::dns::privacy::Cause::new("outbound", outbound), Box::pin(self.open_udp_inner(outbound, first))).await
    }

    async fn open_udp_inner(&self, outbound: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        self.refuse_fake_dial(outbound, first)?;
        self.require_udp_capability(self.udp_capability(outbound, first.port), outbound)?;
        #[cfg(test)]
        {
            let mut datagrams = self.test_datagrams.lock();
            if let Some(datagrams) = datagrams.as_mut() {
                let (expected, pipe) = datagrams.pop_front().ok_or_else(|| anyhow!("test datagram queue empty"))?;
                anyhow::ensure!(expected == outbound, "unexpected test datagram outbound {outbound}");
                return Ok(pipe);
            }
        }
        let binding = self.node_binding(outbound).await?;
        // One absolute deadline for the whole setup (relay hops and protocol handshakes), like
        // opening a TCP stream: a server that accepts TCP and never answers TLS would otherwise
        // hold the flow's task and socket forever, since idle handling starts after setup.
        // Keep the protocol union on the heap: relay setup recursively re-enters
        // this dispatcher and must fit on an ordinary executor/test-thread stack.
        let setup = Box::pin(async {
            Ok(match self.outbounds.get(outbound).ok_or_else(|| anyhow!("unknown outbound {outbound:?}"))? {
                Outbound::Upstream(node) => node.open_udp(&self.proxy_targets[outbound], |_| async { Ok(crate::udp::direct_proxy()) }).await?,
                Outbound::Tuic(s) => s.open_udp().await?,
                Outbound::Juicity(s) => s.open_udp(first).await?,
                Outbound::Mieru(s) => s.open_udp().await?,
                Outbound::WireGuard(s) => s.open_udp().await?,
                Outbound::Masque(node) => node.open_udp().await?,
                Outbound::TrustTunnel(node) => node.open_udp().await?,
                Outbound::Snell(node) => node.open_udp().await?,
                Outbound::Ssh(_) => bail!("SSH direct-tcpip does not carry UDP"),
                Outbound::Reject => bail!("{outbound} rejects UDP"),
                Outbound::Relay => self.open_relay_udp(outbound, first).await?,
                Outbound::Direct => crate::udp::direct(),
                Outbound::BoundDirect(d) => d.open_udp().await?,
                Outbound::Shadowsocks(s) => s.open_udp().await?,
                Outbound::Ssr(s) => s.open_udp().await?,
                Outbound::Trojan(t) => t.open_udp(first).await?,
                Outbound::AnyTls(a) => a.open_udp().await?,
                Outbound::Vless(v) => v.open_udp(first),
                Outbound::Vmess(v) => v.open_udp(first),
                Outbound::Hysteria2(h) => h.open_udp().await?,
                Outbound::Hysteria(h) => h.open_udp().await?,
                Outbound::Mux(m) => m.open_udp(first).await?,
            })
        });
        let result: Result<crate::udp::UdpPipe> = match tokio::time::timeout(OPEN_TIMEOUT, crate::util::with_binding(binding, setup)).await {
            Ok(result) => result,
            Err(elapsed) => Err(anyhow::Error::new(elapsed).context(format!("opening UDP through {outbound:?} timed out after {}s", OPEN_TIMEOUT.as_secs()))),
        };
        if self.smart_node(outbound) {
            return match result {
                Ok(pipe) => Ok(crate::policy::observed_udp(pipe, self.quality.clone(), outbound)),
                Err(error) => {
                    self.quality.lock().record(outbound, Some(&first.host_str()), None);
                    Err(error)
                }
            };
        }
        result
    }

    /// Opens `target` through an outbound already decided on; `None` means rejected.
    pub async fn connect(&self, outbound: &str, target: &Target) -> Result<Option<BoxStream>> {
        Ok(self.open(outbound, target).await?.map(crate::stats::counted))
    }

    /// A service probe uses exactly the previewed decision and guard family, without
    /// connection-log or real-traffic quality registration.
    pub(crate) async fn open_probe_decided(&self, decision: &Decision, target: &Target) -> Result<Option<BoxStream>> {
        self.open_as(&decision.outbound, target, self.exit_family(decision))
            .await
            .map_err(|e| crate::connection_failure::tag(e, self.failure_stage(&decision.outbound), crate::connection_failure::Code::Handshake))
    }

    /// The exit address family a decision's guard requires (`Any` when unguarded).
    pub(crate) fn exit_family(&self, d: &Decision) -> crate::guard::ExitFamily {
        d.guard.map_or(crate::guard::ExitFamily::Any, |i| self.guard.config.defs[i].family)
    }

    /// [`connect`] for the outbound of `d`, keeping its guard's exit family so a dual-stack
    /// node cannot pick the other family for a guarded destination.
    /// The stream is listed as an active connection, so the guard's audit and reroutes can
    /// close it like any other (MITM upstreams included).
    pub async fn connect_decided(&self, d: &Decision, target: &Target, ctx: &ConnInfo) -> Result<Option<BoxStream>> {
        *d.traffic.failure_stage.lock() = self.failure_stage(&d.outbound);
        let started = Instant::now();
        let opening = tokio::time::timeout(
            OPEN_TIMEOUT,
            crate::dns::privacy::because(
                crate::dns::privacy::Cause::new("rule", format!("{},{}", d.rule, d.policy)),
                crate::self_dial::serving(ctx.src, self.open_as(&d.outbound, target, self.exit_family(d))),
            ),
        )
        .await;
        let result = match opening {
            Ok(result) => result,
            Err(elapsed) => Err(elapsed.into()),
        };
        match result {
            Ok(opened) => {
                if opened.is_some() {
                    self.record_connection_quality(&d.outbound, Some(started.elapsed().as_millis() as u64), d.traffic.clone());
                }
                if opened.is_none() {
                    d.traffic.end();
                    d.wait_if_dropped(ctx).await;
                }
                Ok(opened.map(|s| self.counted_live(s, self.live_meta(d, target, ctx))))
            }
            Err(error) => {
                let error = crate::connection_failure::tag(error, self.failure_stage(&d.outbound), crate::connection_failure::Code::Handshake);
                self.record_quality_failure(&d.outbound, &error);
                d.traffic.fail(&error, crate::connection_failure::Code::Handshake);
                Err(error)
            }
        }
    }

    pub(crate) fn failure_stage(&self, outbound: &str) -> crate::connection_failure::Stage {
        if matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_))) {
            crate::connection_failure::Stage::Target
        } else {
            crate::connection_failure::Stage::Node
        }
    }

    pub(super) fn record_connection_quality(&self, outbound: &str, connect_ms: Option<u64>, traffic: Arc<crate::conns::Traffic>) {
        let window = self.connection_quality.read().get(outbound).cloned();
        if let Some(window) = window {
            window.lock().record(crate::stats::quality::now(), connect_ms, traffic);
        }
    }

    pub(super) fn record_quality_failure(&self, outbound: &str, error: &anyhow::Error) {
        let traffic = Arc::new(crate::conns::Traffic::default());
        *traffic.failure_stage.lock() = self.failure_stage(outbound);
        traffic.fail(error, crate::connection_failure::Code::Handshake);
        self.record_connection_quality(outbound, None, traffic);
    }

    /// An exit check opens `target` through `outbound` itself, like a service probe: no
    /// connection log, no real-traffic quality.
    pub(crate) async fn open_probe_via(&self, outbound: &str, target: &Target) -> Result<Option<BoxStream>> {
        self.open_as(outbound, target, crate::guard::ExitFamily::Any)
            .await
            .map_err(|e| crate::connection_failure::tag(e, self.failure_stage(outbound), crate::connection_failure::Code::Handshake))
    }

    pub(super) fn smart_node(&self, outbound: &str) -> bool {
        self.groups.iter().any(|g| matches!(g.kind, GroupKind::Smart { .. }) && g.options.iter().any(|name| name == outbound))
    }

    pub(super) fn open<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        self.open_as(outbound, target, crate::guard::ExitFamily::Any)
    }

    /// [`open`], for a guard whose exit must use `family` (`exit-family=`): the name is
    /// resolved through the node for that family and the node is handed the address, so it
    /// cannot pick the other family itself. An address of the other family is refused.
    pub(super) fn open_as<'a>(
        &'a self,
        outbound: &'a str,
        target: &'a Target,
        family: crate::guard::ExitFamily,
    ) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(crate::dns::privacy::using(self.dns(), crate::dns::privacy::Cause::new("outbound", outbound), async move {
            use crate::guard::ExitFamily;
            let pinned = crate::script::pinned(&target.host_str(), target.port).map(|ip| Target { host: Host::Ip(ip), port: target.port });
            let target = pinned.as_ref().unwrap_or(target);
            self.refuse_fake_dial(outbound, target)?;
            let proxied = !matches!(self.outbounds.get(outbound), Some(Outbound::Reject | Outbound::Direct) | None);
            // A node that tunnels addresses (WireGuard, MASQUE) needs the name resolved first.
            // A guarded name is resolved through that same node, never by this machine's DNS.
            let resolved;
            let target = match &target.host {
                Host::Domain(name) if proxied && family != ExitFamily::Any => {
                    let ip = crate::guard::resolve_through(self, outbound, name, family)
                        .await
                        .map_err(|e| crate::connection_failure::tag(e, crate::connection_failure::Stage::Target, crate::connection_failure::Code::Dns))
                        .with_context(|| format!("resolving guarded {name} through {outbound} for an {} exit", family.name()))?;
                    resolved = Target { host: Host::Ip(ip), port: target.port };
                    &resolved
                }
                Host::Domain(name) if !self.guard.is_empty() && self.guard.domain_guard(name).is_some() && self.resolves_locally(outbound) => {
                    let ip = crate::guard::resolve_through(self, outbound, name, ExitFamily::Any)
                        .await
                        .map_err(|e| crate::connection_failure::tag(e, crate::connection_failure::Stage::Target, crate::connection_failure::Code::Dns))
                        .with_context(|| format!("resolving guarded {name} through {outbound}"))?;
                    resolved = Target { host: Host::Ip(ip), port: target.port };
                    &resolved
                }
                Host::Ip(ip) if proxied && !family.admits(ip) => bail!("the guard's exit is {} only; {ip} is not", family.name()),
                _ => target,
            };
            if family == ExitFamily::V6 {
                return REMOTE_V6.scope(true, self.open_measured(outbound, target)).await;
            }
            self.open_measured(outbound, target).await
        }))
    }

    fn open_measured<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            let start = Instant::now();
            let result = self.open_raw(outbound, target).await;
            if !self.smart_node(outbound) {
                return result;
            }
            match result {
                Ok(Some(stream)) => Ok(Some(crate::policy::observed_stream(stream, self.quality.clone(), outbound, target, start))),
                Err(error) => {
                    self.quality.lock().record(outbound, Some(&target.host_str()), None);
                    Err(error)
                }
                other => other,
            }
        })
    }

    /// The binding a node with `interface=` puts its own connections under (`None`: as usual).
    async fn node_binding(&self, outbound: &str) -> Result<Option<crate::util::Binding>> {
        match self.node_egress.get(outbound) {
            Some((Some(bound), _)) => bound.binding().await,
            _ => Ok(None),
        }
    }

    pub(super) fn open_raw<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            let binding = self.node_binding(outbound).await?;
            crate::util::with_binding(binding, self.open_unbound(outbound, target)).await
        })
    }

    fn open_unbound<'a>(&'a self, outbound: &'a str, target: &'a Target) -> Pin<Box<dyn Future<Output = Result<Option<BoxStream>>> + Send + 'a>> {
        Box::pin(async move {
            // `[General] ipv6 = false` keeps this Mac off IPv6. A node's own IPv6 exit, asked for by
            // a guard's `exit-family=ipv6` or by an exit check, is the node's business: allowed.
            let remote_v6 =
                REMOTE_V6.try_with(|v| *v).unwrap_or(false) && !matches!(self.outbounds.get(outbound), Some(Outbound::Direct | Outbound::BoundDirect(_)));
            if !self.ipv6 && !remote_v6 && matches!(target.host, Host::Ip(IpAddr::V6(_))) {
                bail!("IPv6 is disabled in the current profile");
            }
            #[cfg(test)]
            {
                let queued = self.test_streams.lock().as_mut().map(|streams| streams.pop_front());
                if let Some(queued) = queued {
                    let (expected, stream) = queued.ok_or_else(|| anyhow!("test stream queue empty"))?;
                    anyhow::ensure!(expected == outbound, "unexpected test outbound {outbound}");
                    let delay = self.test_open_delays.lock().pop_front();
                    if let Some(delay) = delay {
                        tokio::time::sleep(delay).await;
                    }
                    return Ok(Some(stream));
                }
            }
            let stream: BoxStream = match self.outbounds.get(outbound).ok_or_else(|| anyhow!("unknown outbound {outbound:?}"))? {
                Outbound::Reject => return Ok(None),
                Outbound::Relay => self.open_relay(outbound, target).await?,
                Outbound::Direct => Box::new(connect_tcp(&target.host_str(), target.port).await?),
                Outbound::BoundDirect(d) => Box::new(d.connect(target).await?),
                Outbound::Upstream(s) => s.connect(target).await?,
                Outbound::Masque(s) => s.connect(target).await?,
                Outbound::TrustTunnel(s) => s.connect(target).await?,
                Outbound::Snell(s) => s.connect(target).await?,
                Outbound::Ssh(s) => s.connect(target).await?,
                Outbound::Tuic(s) => s.connect(target).await?,
                Outbound::Juicity(s) => s.connect(target).await?,
                Outbound::Mieru(s) => s.connect(target).await?,
                Outbound::WireGuard(s) => s.connect(target).await?,
                Outbound::Shadowsocks(s) => s.connect(target).await?,
                Outbound::Ssr(s) => s.connect(target).await?,
                Outbound::Trojan(t) => t.connect(target).await?,
                Outbound::AnyTls(a) => a.connect(target).await?,
                Outbound::Vless(v) => v.connect(target).await?,
                Outbound::Vmess(v) => v.connect(target).await?,
                Outbound::Hysteria2(h) => h.connect(target).await?,
                Outbound::Hysteria(h) => h.connect(target).await?,
                Outbound::Mux(m) => m.connect(target).await?,
            };
            if self.is_proxy(outbound) && !self.resolves_locally(outbound) && matches!(target.host, Host::Domain(_)) {
                crate::dns::privacy::domain_handoff();
            }
            Ok(Some(stream))
        })
    }
}
