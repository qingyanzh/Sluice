//! A node as a share link (`ss://`, `vless://`…), for the app's 编辑 › 拷贝 on the nodes page. Only a link that says everything the node uses is given: each one is
//! read back with the core's own parser (`subscription::parse_link`) and must come back as the
//! same node, else the node has no link (an option links cannot carry, a protocol without a link
//! form). A link that quietly became another node would be worse than none.

use anyhow::{anyhow, bail, Result};
use base64::Engine as _;

use crate::config::ProxyDef;
use crate::transport::Layer;

/// `name`'s share link, or why it has none.
pub fn share_link(name: &str, def: &ProxyDef) -> Result<String> {
    let link = build(name, def)?;
    let (back_name, back) = crate::subscription::parse_link(&link).map_err(|e| anyhow!("the link would not read back: {e:#}"))?;
    if back_name.as_deref() != Some(name) || format!("{back:?}") != format!("{def:?}") {
        bail!("a share link cannot carry every option this node uses");
    }
    Ok(link)
}

fn build(name: &str, def: &ProxyDef) -> Result<String> {
    let fragment = format!("#{}", encode(name));
    let at = |user: &str, server: &str, port: u16| format!("{}@{}:{port}", encode(user), host(server));
    Ok(match def {
        ProxyDef::Shadowsocks { server, port, method, password, plugin: None } => {
            // SIP002 with the credentials as plain text (`method:password`, percent-encoded).
            format!("ss://{}:{}@{}:{port}{fragment}", encode(method), encode(password), host(server))
        }
        ProxyDef::Trojan { server, port, password, sni, skip_cert_verify, layer } => {
            let mut q = Query::default();
            q.add("security", "tls");
            q.opt("sni", sni.as_deref());
            q.flag("allowInsecure", *skip_cert_verify);
            layer_query(&mut q, layer.as_ref())?;
            format!("trojan://{}{}{fragment}", at(password, server, *port), q.text())
        }
        ProxyDef::Vless { server, port, uuid, tls, sni, skip_cert_verify, layer, reality, flow } => {
            let mut q = Query::default();
            q.add("encryption", "none");
            match (reality, tls) {
                (Some(reality), _) => {
                    q.add("security", "reality");
                    q.add("pbk", &reality.public_key);
                    if !reality.short_id.is_empty() {
                        q.add("sid", &reality.short_id);
                    }
                }
                (None, true) => q.add("security", "tls"),
                (None, false) => {}
            }
            q.opt("sni", sni.as_deref());
            q.flag("allowInsecure", *skip_cert_verify);
            q.opt("flow", flow.as_deref());
            layer_query(&mut q, layer.as_ref())?;
            format!("vless://{}{}{fragment}", at(uuid, server, *port), q.text())
        }
        ProxyDef::Vmess { server, port, uuid, method, tls, sni, skip_cert_verify, layer, alter_id } => {
            let mut json = serde_json::json!({
                "v": "2", "ps": name, "add": server, "port": port.to_string(), "id": uuid,
                "aid": alter_id.to_string(), "scy": method, "tls": if *tls { "tls" } else { "" },
            });
            if let Some(sni) = sni {
                json["sni"] = sni.clone().into();
            }
            if *skip_cert_verify {
                json["allowInsecure"] = "1".into();
            }
            let (net, kind, host, path) = match layer {
                None => ("tcp", None, None, None),
                Some(Layer::Ws(o)) if o.headers.is_empty() => ("ws", None, o.host.clone(), Some(o.path.clone())),
                Some(Layer::HttpUpgrade(o)) if o.headers.is_empty() => ("httpupgrade", None, o.host.clone(), Some(o.path.clone())),
                Some(Layer::HttpHeader(o)) if o.headers.is_empty() => ("tcp", Some("http"), o.host.clone(), Some(o.path.clone())),
                Some(Layer::Grpc { service }) => ("grpc", None, None, Some(service.clone())),
                Some(Layer::H2(o)) => ("h2", None, Some(o.hosts.join(",")).filter(|h| !h.is_empty()), Some(o.path.clone())),
                Some(_) => bail!("this transport has no share-link form"),
            };
            json["net"] = net.into();
            if let Some(kind) = kind {
                json["type"] = kind.into();
            }
            if let Some(host) = host {
                json["host"] = host.into();
            }
            if let Some(path) = path {
                json["path"] = path.into();
            }
            format!("vmess://{}", base64::engine::general_purpose::STANDARD.encode(json.to_string()))
        }
        ProxyDef::Hysteria2 { server, port, password, sni, skip_cert_verify, obfs, ports, hop_interval: None, up_mbps: None, down_mbps: None } => {
            let mut q = Query::default();
            q.opt("sni", sni.as_deref());
            q.flag("insecure", *skip_cert_verify);
            if let Some(obfs) = obfs {
                q.add("obfs", "salamander");
                q.add("obfs-password", obfs);
            }
            q.opt("mport", ports.as_deref());
            format!("hysteria2://{}{}{fragment}", at(password, server, *port), q.text())
        }
        ProxyDef::AnyTls { server, port, password, sni, skip_cert_verify, tfo, alpn, udp, client_fingerprint: None, padding_scheme: None } => {
            let mut q = Query::default();
            q.opt("sni", sni.as_deref());
            q.flag("insecure", *skip_cert_verify);
            q.flag("tfo", *tfo);
            if !alpn.is_empty() {
                q.add("alpn", &alpn.join(","));
            }
            if !udp {
                q.add("udp", "false");
            }
            format!("anytls://{}{}{fragment}", at(password, server, *port), q.text())
        }
        ProxyDef::Socks5 { server, port, username, password, tls, sni, skip_cert_verify }
        | ProxyDef::HttpConnect { server, port, username, password, tls, sni, skip_cert_verify } => {
            let scheme = if matches!(def, ProxyDef::Socks5 { .. }) { "socks5" } else { "http" };
            let user = match (username, password) {
                (Some(u), Some(p)) => format!("{}:{}@", encode(u), encode(p)),
                (Some(u), None) => format!("{}:@", encode(u)),
                _ => String::new(),
            };
            let mut q = Query::default();
            q.flag("tls", *tls);
            q.opt("sni", sni.as_deref());
            q.flag("insecure", *skip_cert_verify);
            format!("{scheme}://{user}{}:{port}{}{fragment}", host(server), q.text())
        }
        _ => bail!("this kind of node has no share-link form"),
    })
}

fn layer_query(q: &mut Query, layer: Option<&Layer>) -> Result<()> {
    match layer {
        None => {}
        Some(Layer::Ws(o)) if o.headers.is_empty() => {
            q.add("type", "ws");
            q.add("path", &o.path);
            q.opt("host", o.host.as_deref());
        }
        Some(Layer::HttpUpgrade(o)) if o.headers.is_empty() => {
            q.add("type", "httpupgrade");
            q.add("path", &o.path);
            q.opt("host", o.host.as_deref());
        }
        Some(Layer::HttpHeader(o)) if o.headers.is_empty() => {
            q.add("type", "tcp");
            q.add("headerType", "http");
            q.add("path", &o.path);
            q.opt("host", o.host.as_deref());
        }
        Some(Layer::Grpc { service }) => {
            q.add("type", "grpc");
            q.add("serviceName", service);
        }
        Some(Layer::H2(o)) => {
            q.add("type", "h2");
            q.add("path", &o.path);
            if !o.hosts.is_empty() {
                q.add("host", &o.hosts.join(","));
            }
        }
        Some(_) => bail!("this transport has no share-link form"),
    }
    Ok(())
}

#[derive(Default)]
struct Query(Vec<String>);
impl Query {
    fn add(&mut self, key: &str, value: &str) {
        self.0.push(format!("{key}={}", encode(value)));
    }
    fn opt(&mut self, key: &str, value: Option<&str>) {
        if let Some(v) = value.filter(|v| !v.is_empty()) {
            self.add(key, v);
        }
    }
    fn flag(&mut self, key: &str, on: bool) {
        if on {
            self.add(key, "1");
        }
    }
    fn text(&self) -> String {
        if self.0.is_empty() {
            String::new()
        } else {
            format!("?{}", self.0.join("&"))
        }
    }
}

/// A host for a URL authority: IPv6 in brackets.
fn host(server: &str) -> String {
    if server.contains(':') && !server.starts_with('[') {
        format!("[{server}]")
    } else {
        server.to_string()
    }
}

/// Percent-encodes all but RFC 3986's unreserved characters.
fn encode(text: &str) -> String {
    let mut out = String::with_capacity(text.len());
    for byte in text.bytes() {
        if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~') {
            out.push(byte as char);
        } else {
            out.push_str(&format!("%{byte:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Every link given reads back as the same node (the guard), for each protocol's options.
    #[test]
    fn links_read_back_as_the_same_node() {
        for line in [
            "ss://YWVzLTEyOC1nY206cHc@hk1.example.net:20001#%E9%A6%99%E6%B8%AF%2001",
            "ss://2022-blake3-aes-128-gcm:a%2Fb%3Dc@1.2.3.4:8388#SS%202022",
            "trojan://p%40ss@t.example:443?security=tls&sni=t.example&type=ws&path=%2Fws&host=cdn.example#Trojan%20WS",
            "trojan://pw@t.example:443?security=tls&type=grpc&serviceName=svc&allowInsecure=1#Trojan%20gRPC",
            "vless://11111111-2222-3333-4444-555555555555@v.example:443?encryption=none&security=reality&pbk=Z-H1G6DuyXqKdMFWqQQ8x8D8rSAeWVJhXJMUt8LnZ0w&sid=6ba85179e30d4fc2&sni=www.apple.com&flow=xtls-rprx-vision#VLESS%20Reality",
            "vless://11111111-2222-3333-4444-555555555555@v.example:443?encryption=none&security=tls&sni=v.example&type=h2&path=%2Fh&host=a.example,b.example#VLESS%20H2",
            "hysteria2://pw@h.example:443?sni=h.example&obfs=salamander&obfs-password=x&insecure=1#Hy2",
            "anytls://pw@a.example:443?sni=a.example&alpn=h2,http%2F1.1#AnyTLS",
            "socks5://u:p@[2001:db8::1]:1080#SOCKS",
            "http://u:p@h.example:8080?tls=1&sni=h.example#HTTPS",
        ] {
            let (name, def) = crate::subscription::parse_link(line).unwrap();
            let name = name.unwrap();
            let link = share_link(&name, &def).unwrap_or_else(|e| panic!("{line}: {e:#}"));
            let (back_name, back) = crate::subscription::parse_link(&link).unwrap();
            assert_eq!(back_name.as_deref(), Some(name.as_str()), "{link}");
            assert_eq!(format!("{back:?}"), format!("{def:?}"), "{link}");
        }
        // vmess, from a proxy line (its link is JSON).
        let cfg = crate::config::Config::parse(
            "[Proxy]\nV = vmess, v.example, 443, username=11111111-2222-3333-4444-555555555555, ws=true, ws-path=/v, tls=true, sni=v.example\n",
        )
        .unwrap();
        let (name, def) = &cfg.proxies[0];
        let link = share_link(name, def).unwrap();
        assert!(link.starts_with("vmess://"));
    }

    /// A node a link cannot fully say has no link, rather than a link to another node.
    #[test]
    fn a_node_links_cannot_say_has_none() {
        let cfg =
            crate::config::Config::parse("[Proxy]\nS = snell, s.example, 443, psk=x, version=4\nH = hysteria2, h.example, 443, password=p, up=50, down=100\n")
                .unwrap();
        for (name, def) in &cfg.proxies {
            assert!(share_link(name, def).is_err(), "{name} must have no link");
        }
    }
}
