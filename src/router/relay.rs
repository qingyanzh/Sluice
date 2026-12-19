//! Relay chains: building each hop of a `relay` group over the previous one, for TCP and UDP.
use super::*;

impl Router {
    pub(super) fn relay_nodes(&self, name: &str, visiting: &mut Vec<String>) -> Result<Vec<String>> {
        if visiting.len() >= 16 || visiting.iter().any(|n| n == name) {
            bail!("relay policy loop involving {name:?}");
        }
        visiting.push(name.to_string());
        let result = if let Some(group) = self.group(name).filter(|g| g.kind == GroupKind::Relay) {
            if group.options.len() < 2 || !group.sources.is_empty() {
                bail!("relay group {name:?} needs at least two explicitly ordered hops");
            }
            let mut nodes = Vec::new();
            for option in &group.options {
                nodes.extend(self.relay_nodes(option, visiting)?);
            }
            if nodes.len() > 16 {
                bail!("relay group {name:?} exceeds 16 hops");
            }
            // A program's port is on this Mac: reached through another node it is not there.
            if let Some(hop) = nodes.iter().skip(1).find(|n| matches!(self.outbounds.get(n.as_str()), Some(Outbound::Upstream(u)) if u.runs_program())) {
                bail!("relay group {name:?}: external program node {hop:?} can only be the first hop");
            }
            nodes
        } else if self.proxy_targets.contains_key(name) {
            vec![name.to_string()]
        } else if self.group(name).is_some() {
            let selected = self.resolve(name)?;
            self.relay_nodes(&selected, visiting)?
        } else {
            bail!("relay hop {name:?} must resolve to a proxy node");
        };
        visiting.pop();
        Ok(result)
    }

    pub(super) async fn open_relay(&self, name: &str, target: &Target) -> Result<BoxStream> {
        let nodes = self.relay_nodes(name, &mut Vec::new())?;
        self.nodes_tcp(&nodes, target).await
    }

    pub(super) fn nodes_tcp<'a>(&'a self, nodes: &'a [String], target: &'a Target) -> Pin<Box<dyn Future<Output = Result<BoxStream>> + Send + 'a>> {
        Box::pin(async move {
            let (last, prefix) = nodes.split_last().ok_or_else(|| anyhow!("empty relay"))?;
            if prefix.is_empty() {
                return self.open(last, target).await?.ok_or_else(|| anyhow!("relay entry rejected connection"));
            }
            let endpoint = &self.proxy_targets[last];
            let outbound = &self.outbounds[last];
            let result = match outbound {
                Outbound::Hysteria2(node) => {
                    let path =
                        if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)? };
                    let isolated = node.isolated();
                    let wire = crate::quic_pipe::through_route(path, prefix, isolated.connect(target)).await?;
                    Ok(crate::util::keep_stream(wire, isolated))
                }
                Outbound::Hysteria(node) => {
                    let path =
                        if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)? };
                    let isolated = node.isolated();
                    let wire = crate::quic_pipe::through_route(path, prefix, isolated.connect(target)).await?;
                    Ok(crate::util::keep_stream(wire, isolated))
                }
                Outbound::Tuic(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                }
                Outbound::Juicity(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                }
                Outbound::WireGuard(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                }
                Outbound::Masque(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                }
                Outbound::TrustTunnel(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.connect(target)).await
                }
                _ => {
                    let wire = self.nodes_tcp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::with_route(
                        prefix,
                        crate::transport::through(wire, async {
                            match outbound {
                                Outbound::Upstream(node) => node.connect(target).await,
                                Outbound::Masque(node) => node.connect(target).await,
                                Outbound::TrustTunnel(node) => node.connect(target).await,
                                Outbound::Snell(node) => node.connect(target).await,
                                Outbound::Ssh(node) => node.connect(target).await,
                                Outbound::Shadowsocks(node) => node.connect(target).await,
                                Outbound::Ssr(node) => node.connect(target).await,
                                Outbound::Trojan(node) => node.connect(target).await,
                                Outbound::Vless(node) => node.connect(target).await,
                                Outbound::Vmess(node) => node.connect(target).await,
                                Outbound::AnyTls(node) => node.isolated().connect(target).await,
                                Outbound::Mux(node) => node.connect_unshared(target).await,
                                Outbound::Mieru(node) => node.connect(target).await,
                                _ => bail!("unsupported relay hop {last:?}"),
                            }
                        }),
                    )
                    .await
                }
            };
            result.with_context(|| format!("relay hop {last:?}"))
        })
    }

    pub(super) async fn open_relay_udp(&self, name: &str, first: &Target) -> Result<crate::udp::UdpPipe> {
        let nodes = self.relay_nodes(name, &mut Vec::new())?;
        self.nodes_udp(&nodes, first).await
    }

    /// Keep each hopping destination in its own nested association, including
    /// prefixes whose UDP transport pins the initial target or remote flow.
    pub(super) fn hopping_udp_prefix(&self, nodes: &[String]) -> Result<crate::udp::UdpPipe> {
        let cfg = Config {
            proxies: self.proxy_defs.iter().filter(|(name, _)| nodes.contains(name)).cloned().collect(),
            rules: vec![Rule::parse("FINAL,DIRECT")?],
            general: crate::config::General { ipv6: Some(self.ipv6), ..Default::default() },
            ..Default::default()
        };
        let router = Arc::new(Router::new(&cfg)?);
        let nodes = nodes.to_vec();
        let (app, mut side) = crate::udp::pipe_pair();
        tokio::spawn(async move {
            let mut paths = HashMap::<String, (tokio::sync::mpsc::Sender<crate::udp::Packet>, Instant)>::new();
            while let Some(packet) = side.rx.recv().await {
                let key = packet.addr.to_string();
                paths.retain(|_, (tx, used)| !tx.is_closed() && used.elapsed() < Duration::from_secs(120));
                if !paths.contains_key(&key) {
                    let pipe = match router.nodes_udp(&nodes, &packet.addr).await {
                        Ok(pipe) => pipe,
                        Err(error) => {
                            warn!("port-hopping relay path to {}: {error:#}", packet.addr);
                            continue;
                        }
                    };
                    if paths.len() >= 16 {
                        if let Some(oldest) = paths.iter().min_by_key(|(_, (_, used))| *used).map(|(key, _)| key.clone()) {
                            paths.remove(&oldest);
                        }
                    }
                    paths.insert(key.clone(), (pipe.tx, Instant::now()));
                    let mut rx = pipe.rx;
                    let back = side.tx.clone();
                    tokio::spawn(async move {
                        loop {
                            tokio::select! {
                                _ = back.closed() => break,
                                packet = rx.recv() => match packet {
                                    Some(packet) => if back.send(packet).await.is_err() { break; },
                                    None => break,
                                }
                            }
                        }
                    });
                }
                if let Some((tx, used)) = paths.get_mut(&key) {
                    *used = Instant::now();
                    let _ = tx.send(packet).await;
                }
            }
        });
        Ok(app)
    }

    pub(super) fn nodes_udp<'a>(&'a self, nodes: &'a [String], first: &'a Target) -> Pin<Box<dyn Future<Output = Result<crate::udp::UdpPipe>> + Send + 'a>> {
        Box::pin(async move {
            self.require_udp_capability(self.udp_chain_capability(nodes, first.port), "relay")?;
            let (last, prefix) = nodes.split_last().ok_or_else(|| anyhow!("empty relay"))?;
            if prefix.is_empty() {
                return self.open_udp(last, first).await;
            }
            let endpoint = &self.proxy_targets[last];
            let result = match &self.outbounds[last] {
                Outbound::Upstream(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::transport::through(wire, node.open_udp(endpoint, |relay| async move { self.nodes_udp(prefix, &relay).await })).await
                }
                Outbound::Shadowsocks(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::Ssr(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::Tuic(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::Juicity(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp(first)).await
                }
                Outbound::WireGuard(node) => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::Hysteria2(node) => {
                    let path =
                        if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)? };
                    let isolated = node.isolated();
                    let pipe = crate::quic_pipe::through_route(path, prefix, isolated.open_udp()).await?;
                    Ok(crate::udp::keep_pipe(pipe, isolated))
                }
                Outbound::Hysteria(node) => {
                    let path =
                        if node.hopping() { self.hopping_udp_prefix(prefix)? } else { self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)? };
                    let isolated = node.isolated();
                    let pipe = crate::quic_pipe::through_route(path, prefix, isolated.open_udp()).await?;
                    Ok(crate::udp::keep_pipe(pipe, isolated))
                }
                Outbound::Masque(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::TrustTunnel(node) if node.requires_udp() => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp()).await
                }
                Outbound::Mux(node) if node.udp_requires_datagrams() => {
                    let path = self.nodes_udp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::quic_pipe::through_route(path, prefix, node.open_udp_unshared(first)).await
                }
                Outbound::Mux(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::transport::through(wire, node.open_udp_unshared(first)).await
                }
                Outbound::Mieru(node) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    crate::transport::through(wire, node.open_udp()).await
                }
                Outbound::Masque(_)
                | Outbound::TrustTunnel(_)
                | Outbound::Snell(_)
                | Outbound::Trojan(_)
                | Outbound::Vless(_)
                | Outbound::Vmess(_)
                | Outbound::AnyTls(_) => {
                    let wire = self.nodes_tcp(prefix, endpoint).await.map_err(relay_node_failure)?;
                    match &self.outbounds[last] {
                        Outbound::Masque(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::TrustTunnel(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::Snell(node) => crate::transport::through(wire, node.open_udp()).await,
                        Outbound::Trojan(node) => node.open_udp_over(wire, first).await,
                        Outbound::Vless(node) => node.open_udp_over(wire, first).await,
                        Outbound::Vmess(node) => node.open_udp_over(wire, first).await,
                        Outbound::AnyTls(node) => node.open_udp_over(wire).await,
                        _ => unreachable!(),
                    }
                }
                _ => bail!("relay hop {last:?} cannot carry UDP"),
            };
            result.with_context(|| format!("relay UDP hop {last:?}"))
        })
    }
}

/// A prefix's target is the next proxy server, not the user's destination.
fn relay_node_failure(error: anyhow::Error) -> anyhow::Error {
    use crate::connection_failure::{Code, Failure, Stage};
    let failure = Failure::of(&error, Stage::Node, Code::Handshake);
    Failure::new(failure.code, Stage::Node).wrap(error)
}
