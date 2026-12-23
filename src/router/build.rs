//! Builds an outbound from its definition in the profile.

use super::*;

/// The outbound for one proxy definition. Fails when its settings cannot be used
/// (a malformed UUID or key, an unknown cipher, ...).
pub(crate) fn build_outbound(name: &str, def: &ProxyDef) -> Result<Outbound> {
    if let Host::Domain(host) = def.endpoint().host {
        if host.is_empty() || host.chars().any(|c| c.is_whitespace() || c.is_control() || matches!(c, ',' | '"' | '=' | '[' | ']')) {
            bail!("invalid proxy server address");
        }
    }
    let outbound = build_base(name, def)?;
    let Some(mux) = def.mux_options() else { return Ok(outbound) };
    let base = match outbound {
        Outbound::Shadowsocks(s) => crate::proxy::singmux::Base::Shadowsocks(s),
        Outbound::Vmess(s) => crate::proxy::singmux::Base::Vmess(s),
        Outbound::Vless(s) => crate::proxy::singmux::Base::Vless(s),
        Outbound::Trojan(s) => crate::proxy::singmux::Base::Trojan(s),
        _ => bail!("{name}: smux is only supported on ss, vmess, vless and trojan nodes"),
    };
    Ok(Outbound::Mux(Box::new(crate::proxy::singmux::Mux::new(base, mux.clone()))))
}

fn build_base(name: &str, def: &ProxyDef) -> Result<Outbound> {
    let tls_options = def.tls_options();
    let configure_tls = |transport: Transport| transport.with_tls_options(&tls_options);
    Ok(match def.underlying().clone() {
        ProxyDef::UdpDisabled(_) | ProxyDef::TlsConfigured { .. } | ProxyDef::Muxed { .. } | ProxyDef::Egress { .. } => unreachable!(),
        ProxyDef::WireGuard(config) => Outbound::WireGuard(crate::proxy::wireguard::WireGuard::new(config)),
        ProxyDef::Tuic(mut config) => {
            config.check = tls_options.check.clone();
            Outbound::Tuic(config)
        }
        ProxyDef::Juicity(config) => Outbound::Juicity(config),
        ProxyDef::Mieru(config) => Outbound::Mieru(config),
        ProxyDef::Masque(config) => Outbound::Masque(crate::proxy::masque::Masque::new(config)?.with_check(&tls_options)?),
        ProxyDef::TrustTunnel(config) => Outbound::TrustTunnel(crate::proxy::trust_tunnel::TrustTunnel::new(config)?.with_check(&tls_options)?),
        ProxyDef::Snell(config) => Outbound::Snell(crate::proxy::snell::Snell::new(config)?),
        ProxyDef::Ssh(config) => Outbound::Ssh(config),
        ProxyDef::External(program) => {
            let transport = Transport::new("127.0.0.1".into(), program.port, false, None, false, None)?;
            Outbound::Upstream(crate::upstream::Upstream::new(transport, crate::upstream::Protocol::Socks5, None, None)?.with_program(program))
        }
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?,
            crate::upstream::Protocol::Socks5,
            username,
            password,
        )?),
        ProxyDef::H2Connect { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::http2(server, port, tls, sni, skip_cert_verify)?)?,
            crate::upstream::Protocol::H2Connect,
            username,
            password,
        )?),
        ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } => Outbound::Upstream(crate::upstream::Upstream::new(
            configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, None)?)?,
            crate::upstream::Protocol::HttpConnect,
            username,
            password,
        )?),

        ProxyDef::Shadowsocks { server, port, method, password, plugin } => Outbound::Shadowsocks(SsServer::new(server, port, &method, &password, plugin)?),
        ProxyDef::Direct(config) if config.interface.is_empty() => Outbound::Direct,
        ProxyDef::Direct(config) => Outbound::BoundDirect(crate::direct::BoundDirect::new(config)),
        ProxyDef::Ssr(config) => Outbound::Ssr(crate::proxy::ssr::SsrServer::new(config)?),
        ProxyDef::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint, padding_scheme } => {
            let transport =
                Transport::anytls(server, port, sni, skip_cert_verify, &alpn, tfo, client_fingerprint.as_deref())?.with_tls_options(&tls_options)?;
            Outbound::AnyTls(crate::proxy::anytls::AnyTlsServer::new(transport, &password, udp).with_padding_scheme(padding_scheme.as_deref())?)
        }
        ProxyDef::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
            Outbound::Trojan(TrojanServer::new(configure_tls(Transport::new(server, port, true, sni, skip_cert_verify, layer)?)?, &password))
        }
        ProxyDef::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
            let reality = match reality {
                Some(r) => Some(crate::proxy::reality::RealityOpts::parse(
                    &r.public_key,
                    &r.short_id,
                    sni.as_deref().ok_or_else(|| anyhow!("REALITY node {name:?} needs sni"))?,
                )?),
                None => None,
            };
            Outbound::Vless(VlessServer::new(
                configure_tls(Transport::with_reality(server, port, tls, sni, skip_cert_verify, layer, reality)?)?,
                &uuid,
                flow.as_deref(),
            )?)
        }
        ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, up_mbps, down_mbps } => Outbound::Hysteria2(
            Hy2Server::new(server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval, &tls_options.check)?
                .with_bandwidth(crate::proxy::hysteria::rate_bps(up_mbps.unwrap_or(0))?, crate::proxy::hysteria::rate_bps(down_mbps.unwrap_or(0))?),
        ),
        ProxyDef::Hysteria { server, port, auth, sni, skip_cert_verify, obfs, alpn, up_mbps, down_mbps, ports, hop_interval } => {
            Outbound::Hysteria(HysteriaServer::new(crate::proxy::hysteria::Settings {
                server,
                port,
                auth,
                sni,
                skip_cert_verify,
                check: tls_options.check.clone(),
                obfs,
                alpn,
                up_mbps,
                down_mbps,
                ports,
                hop_interval,
            })?)
        }
        ProxyDef::Vmess { server, port, uuid, method, tls, sni, skip_cert_verify, layer, alter_id } => {
            let transport = configure_tls(Transport::new(server, port, tls, sni, skip_cert_verify, layer)?)?;
            Outbound::Vmess(VmessServer::new(transport, &uuid, &method, alter_id)?)
        }
    })
}
