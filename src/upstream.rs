//! Standard TCP proxy outbounds, reusable at every ordered relay hop.
use crate::connection_failure::{tag, Code, Failure, Stage};
use crate::{
    transport::Transport,
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Context, Result};
use base64::Engine;
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};

#[derive(Clone, Copy)]
pub enum Protocol {
    Socks5,
    HttpConnect,
    H2Connect,
}

pub struct Upstream {
    transport: Transport,
    protocol: Protocol,
    username: Option<String>,
    password: Option<String>,
    /// The program behind an external node, started before the first connection.
    program: Option<std::sync::Arc<crate::external::Program>>,
}

impl Upstream {
    pub fn new(transport: Transport, protocol: Protocol, username: Option<String>, password: Option<String>) -> Result<Self> {
        if username.is_some() != password.is_some() {
            bail!("proxy authentication needs both username and password");
        }
        if let (Some(user), Some(pass)) = (&username, &password) {
            if [user, pass].iter().any(|v| v.contains(['\r', '\n'])) {
                bail!("proxy credentials contain unsupported separators");
            }
            if matches!(protocol, Protocol::Socks5) && (!(1..=255).contains(&user.len()) || !(1..=255).contains(&pass.len())) {
                bail!("SOCKS5 username and password must each be 1–255 bytes");
            }
            if matches!(protocol, Protocol::HttpConnect | Protocol::H2Connect) && user.contains(':') {
                bail!("HTTP proxy username cannot contain a colon");
            }
        }
        Ok(Self { transport, protocol, username, password, program: None })
    }
    /// An external node: its program is started (and waited for) before each connection.
    pub fn with_program(mut self, program: crate::external::Program) -> Self {
        self.program = Some(std::sync::Arc::new(program));
        self
    }
    /// An external node: it listens on this Mac only, so it can only be a chain's first hop.
    pub fn supports_udp(&self) -> bool {
        matches!(self.protocol, Protocol::Socks5)
    }

    pub fn runs_program(&self) -> bool {
        self.program.is_some()
    }
    async fn program_ready(&self) -> Result<()> {
        match &self.program {
            Some(program) => program.ensure().await,
            None => Ok(()),
        }
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        self.program_ready().await?;
        tokio::time::timeout(std::time::Duration::from_secs(10), async {
            let wire = self.transport.connect().await.context("connect to upstream proxy")?;
            let result = match self.protocol {
                Protocol::Socks5 => self.socks(wire, target).await,
                Protocol::HttpConnect => self.http(wire, target).await,
                Protocol::H2Connect => crate::proxy::h2_connect::connect(wire, target, self.username.as_deref().zip(self.password.as_deref())).await,
            };
            result.map_err(|e| tag(e, Stage::Node, Code::Handshake))
        })
        .await
        .map_err(|elapsed| tag(anyhow::Error::new(elapsed).context("upstream proxy handshake timed out"), Stage::Node, Code::Timeout))?
    }
    async fn socks(&self, mut wire: BoxStream, target: &Target) -> Result<BoxStream> {
        self.socks_command(&mut wire, 1, target).await?;
        Ok(wire)
    }
    async fn socks_command(&self, wire: &mut BoxStream, command: u8, target: &Target) -> Result<Target> {
        let method = if self.username.is_some() { 2 } else { 0 };
        wire.write_all(&[5, 1, method]).await?;
        wire.flush().await?;
        let mut reply = [0; 2];
        wire.read_exact(&mut reply).await?;
        if reply != [5, method] {
            return Err(Failure::new(Code::Authentication, Stage::Node).error("SOCKS5 server rejected the requested authentication method"));
        }
        if let (Some(user), Some(pass)) = (&self.username, &self.password) {
            let mut auth = vec![1, user.len() as u8];
            auth.extend_from_slice(user.as_bytes());
            auth.push(pass.len() as u8);
            auth.extend_from_slice(pass.as_bytes());
            wire.write_all(&auth).await?;
            wire.flush().await?;
            wire.read_exact(&mut reply).await?;
            if reply != [1, 0] {
                return Err(Failure::new(Code::Authentication, Stage::Node).error("SOCKS5 authentication failed"));
            }
        }
        let mut request = vec![5, command, 0];
        target.write_socks_addr(&mut request)?;
        wire.write_all(&request).await?;
        wire.flush().await?;
        let mut response = [0; 3];
        wire.read_exact(&mut response).await?;
        if response[0] != 5 || response[2] != 0 {
            bail!("invalid SOCKS5 connect response");
        }
        if response[1] != 0 {
            return Err(if command == 1 { Failure::socks_status(response[1]) } else { Failure::new(Code::Handshake, Stage::Node) }
                .error(format!("SOCKS5 connect rejected (status {})", response[1])));
        }
        crate::udp::read_socks_addr(wire).await.context("SOCKS5 bound address")
    }
    pub async fn open_udp<F, Fut>(&self, server: &Target, path: F) -> Result<crate::udp::UdpPipe>
    where
        F: FnOnce(Target) -> Fut,
        Fut: std::future::Future<Output = Result<crate::udp::UdpPipe>>,
    {
        if !matches!(self.protocol, Protocol::Socks5) {
            bail!("HTTP CONNECT cannot carry UDP");
        }
        self.program_ready().await?;
        let mut control = self.transport.connect().await?;
        let mut relay = tokio::time::timeout(std::time::Duration::from_secs(10), self.socks_command(&mut control, 3, &Target::new("0.0.0.0", 0))).await??;
        if matches!(relay.host, crate::util::Host::Ip(ip) if ip.is_unspecified()) {
            relay.host = server.host.clone();
        }
        if relay.port == 0 {
            bail!("SOCKS5 returned an invalid UDP relay port");
        }
        let mut network = path(relay.clone()).await?;
        let (app, mut side) = crate::udp::pipe_pair();
        tokio::spawn(async move {
            use tokio::sync::mpsc::error::TrySendError;
            let mut control_byte = [0u8; 1];
            // Only the relay the server named may answer: a datagram from any other address
            // claiming some remote source is not a reply. (A relay given by name is matched
            // by port, its address being whatever that name resolved to.)
            let from_relay = |addr: &Target| {
                addr.port == relay.port
                    && match (&relay.host, &addr.host) {
                        (crate::util::Host::Ip(want), crate::util::Host::Ip(got)) => crate::process::canonical(*want) == crate::process::canonical(*got),
                        _ => true,
                    }
            };
            // Sends never wait: with a queue full in either direction the datagram is dropped,
            // as UDP may, so closing the association or the control connection is seen at once.
            loop {
                tokio::select! {
                    _ = side.tx.closed() => break,
                    _ = control.read(&mut control_byte) => break,
                    packet = side.rx.recv() => match packet {
                        Some(packet) => {
                            let mut data = vec![0, 0, 0];
                            if packet.addr.write_socks_addr(&mut data).is_err() { continue; }
                            data.extend_from_slice(&packet.data);
                            if let Err(TrySendError::Closed(_)) = network.tx.try_send(crate::udp::Packet { addr: relay.clone(), data }) { break; }
                        }, None => break,
                    },
                    packet = network.rx.recv() => match packet {
                        Some(packet) => {
                            if !from_relay(&packet.addr) || !packet.data.starts_with(&[0, 0, 0]) { continue; }
                            let Some((addr, offset)) = crate::udp::parse_socks_addr(&packet.data[3..]) else { continue; };
                            if let Err(TrySendError::Closed(_)) = side.tx.try_send(crate::udp::Packet { addr, data: packet.data[3 + offset..].to_vec() }) { break; }
                        }, None => break,
                    },
                }
            }
        });
        Ok(app)
    }
    async fn http(&self, mut wire: BoxStream, target: &Target) -> Result<BoxStream> {
        let authority = target.to_string();
        if authority.contains(['\r', '\n', ' ']) {
            bail!("invalid CONNECT target");
        }
        let auth = match (&self.username, &self.password) {
            (Some(user), Some(pass)) => {
                format!("Proxy-Authorization: Basic {}\r\n", base64::engine::general_purpose::STANDARD.encode(format!("{user}:{pass}")))
            }
            _ => String::new(),
        };
        wire.write_all(format!("CONNECT {authority} HTTP/1.1\r\nHost: {authority}\r\n{auth}\r\n").as_bytes()).await?;
        wire.flush().await?;
        // BufReader preserves tunnel bytes read ahead with the response headers.
        let mut wire = BufReader::new(wire);
        for _ in 0..4 {
            let mut limited = wire.take(16_385);
            let mut first = Vec::new();
            if limited.read_until(b'\n', &mut first).await? == 0 {
                bail!("HTTP proxy closed before CONNECT response");
            }
            let line = std::str::from_utf8(&first).context("invalid CONNECT status line")?;
            let mut fields = line.split_whitespace();
            if !matches!(fields.next(), Some("HTTP/1.1" | "HTTP/1.0")) {
                bail!("invalid HTTP proxy response");
            }
            let status: u16 = fields.next().ok_or_else(|| anyhow!("missing CONNECT status"))?.parse()?;
            let mut length = first.len();
            loop {
                let mut line = Vec::new();
                let count = limited.read_until(b'\n', &mut line).await?;
                length += count;
                if length > 16_384 {
                    bail!("CONNECT response headers exceed 16 KiB");
                }
                if count == 0 {
                    bail!("incomplete CONNECT response headers");
                }
                if line == b"\r\n" || line == b"\n" {
                    break;
                }
            }
            wire = limited.into_inner();
            if (200..300).contains(&status) {
                return Ok(Box::new(wire));
            }
            if !(100..200).contains(&status) {
                return Err(Failure::http_status(status).error(format!("HTTP CONNECT rejected (status {status})")));
            }
        }
        bail!("too many informational CONNECT responses")
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::Arc;
    use tokio::net::{TcpListener, TcpStream};

    async fn read_connect<R: tokio::io::AsyncRead + Unpin>(wire: R) -> BufReader<R> {
        let mut reader = BufReader::new(wire);
        let mut first = String::new();
        reader.read_line(&mut first).await.unwrap();
        assert!(first.starts_with("CONNECT "));
        loop {
            let mut line = String::new();
            reader.read_line(&mut line).await.unwrap();
            if line == "\r\n" {
                break;
            }
        }
        reader
    }
    #[tokio::test]
    async fn http_connect_preserves_early_payload_and_rejects_errors_or_oversized_headers() {
        for response in [
            b"HTTP/1.1 200 Connection established\r\n\r\nhello".to_vec(),
            b"HTTP/1.1 407 Authentication required\r\n\r\n".to_vec(),
            format!("HTTP/1.1 200 OK\r\nX-Padding: {}\r\n\r\n", "x".repeat(17_000)).into_bytes(),
        ] {
            let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
            let port = listener.local_addr().unwrap().port();
            let success = response.ends_with(b"hello");
            let server = tokio::spawn(async move {
                let (wire, _) = listener.accept().await.unwrap();
                let mut wire = read_connect(wire).await;
                let _ = wire.write_all(&response).await;
            });
            let node = Upstream::new(Transport::new("127.0.0.1".into(), port, false, None, false, None).unwrap(), Protocol::HttpConnect, None, None).unwrap();
            match node.connect(&Target::new("example.invalid", 443)).await {
                Ok(mut wire) => {
                    assert!(success);
                    let mut data = [0; 5];
                    wire.read_exact(&mut data).await.unwrap();
                    assert_eq!(&data, b"hello");
                }
                Err(_) => assert!(!success),
            }
            server.await.unwrap();
        }
    }
    #[tokio::test]
    async fn authenticated_http_to_socks_chain_reaches_ipv6_target_in_order() {
        let entry = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let entry_port = entry.local_addr().unwrap().port();
        let exit = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let exit_addr = exit.local_addr().unwrap();
        let first = tokio::spawn(async move {
            let (wire, _) = entry.accept().await.unwrap();
            let mut wire = BufReader::new(wire);
            let mut line = String::new();
            wire.read_line(&mut line).await.unwrap();
            assert_eq!(line, format!("CONNECT {exit_addr} HTTP/1.1\r\n"));
            let mut auth = false;
            loop {
                line.clear();
                wire.read_line(&mut line).await.unwrap();
                if line == "\r\n" {
                    break;
                }
                if line.starts_with("Proxy-Authorization:") {
                    assert_eq!(line, "Proxy-Authorization: Basic dXNlcjpwYXNz\r\n");
                    auth = true;
                }
            }
            assert!(auth);
            wire.write_all(b"HTTP/1.1 200 OK\r\n\r\n").await.unwrap();
            let mut next = TcpStream::connect(exit_addr).await.unwrap();
            let _ = tokio::io::copy_bidirectional(&mut wire, &mut next).await;
        });
        let last = tokio::spawn(async move {
            let (mut wire, _) = exit.accept().await.unwrap();
            let mut greeting = [0; 3];
            wire.read_exact(&mut greeting).await.unwrap();
            assert_eq!(greeting, [5, 1, 2]);
            wire.write_all(&[5, 2]).await.unwrap();
            let mut auth = [0; 11];
            wire.read_exact(&mut auth).await.unwrap();
            assert_eq!(&auth, b"\x01\x04user\x04pass");
            wire.write_all(&[1, 0]).await.unwrap();
            wire.read_exact(&mut greeting).await.unwrap();
            assert_eq!(greeting, [5, 1, 0]);
            let target = crate::udp::read_socks_addr(&mut wire).await.unwrap();
            assert_eq!(target.to_string(), "[2001:db8::9]:443");
            wire.write_all(&[5, 0, 0, 1, 127, 0, 0, 1, 0, 0]).await.unwrap();
            let mut request = [0; 4];
            wire.read_exact(&mut request).await.unwrap();
            assert_eq!(&request, b"ping");
            wire.write_all(b"pong").await.unwrap();
        });
        let text = format!("[Proxy]\nEntry=http,127.0.0.1,{entry_port},username=user,password=pass\nExit=socks5,127.0.0.1,{},username=user,password=pass\n[Proxy Group]\nChain=relay,Entry,Exit\n[Rule]\nFINAL,Chain",exit_addr.port());
        let router = crate::router::Router::new(&crate::config::Config::parse(&text).unwrap()).unwrap();
        let mut wire = router.connect("Chain", &Target::new("2001:db8::9", 443)).await.unwrap().unwrap();
        wire.write_all(b"ping").await.unwrap();
        let mut reply = [0; 4];
        tokio::time::timeout(std::time::Duration::from_secs(2), wire.read_exact(&mut reply)).await.unwrap().unwrap();
        assert_eq!(&reply, b"pong");
        last.await.unwrap();
        first.abort();
        assert!(router.open_udp("Chain", &Target::new("example.invalid", 443)).await.is_err());
    }
    #[tokio::test]
    async fn https_connect_uses_tls_and_rejects_untrusted_certificates_by_default() {
        let cert = rcgen::generate_simple_self_signed(vec!["localhost".into()]).unwrap();
        let key = rustls::pki_types::PrivateKeyDer::Pkcs8(rustls::pki_types::PrivatePkcs8KeyDer::from(cert.key_pair.serialize_der()));
        let config = rustls::ServerConfig::builder_with_provider(Arc::new(rustls::crypto::ring::default_provider()))
            .with_safe_default_protocol_versions()
            .unwrap()
            .with_no_client_auth()
            .with_single_cert(vec![cert.cert.der().clone()], key)
            .unwrap();
        let acceptor = tokio_rustls::TlsAcceptor::from(Arc::new(config));
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let (socket, _) = listener.accept().await.unwrap();
            let _ = acceptor.accept(socket).await;
            let (socket, _) = listener.accept().await.unwrap();
            let wire = acceptor.accept(socket).await.unwrap();
            let mut wire = read_connect(wire).await;
            wire.write_all(b"HTTP/1.1 200 OK\r\n\r\nsecure").await.unwrap();
            wire.flush().await.unwrap();
        });
        let node = |skip| {
            Upstream::new(Transport::new("127.0.0.1".into(), port, true, Some("localhost".into()), skip, None).unwrap(), Protocol::HttpConnect, None, None)
                .unwrap()
        };
        assert!(node(false).connect(&Target::new("target.invalid", 443)).await.is_err());
        let mut wire = node(true).connect(&Target::new("target.invalid", 443)).await.unwrap();
        let mut data = [0; 6];
        wire.read_exact(&mut data).await.unwrap();
        assert_eq!(&data, b"secure");
        server.await.unwrap();
    }
    #[tokio::test]
    async fn socks_authentication_cannot_silently_downgrade() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = tokio::spawn(async move {
            let (mut wire, _) = listener.accept().await.unwrap();
            let mut req = [0; 3];
            wire.read_exact(&mut req).await.unwrap();
            assert_eq!(req, [5, 1, 2]);
            wire.write_all(&[5, 0]).await.unwrap();
        });
        let node = Upstream::new(
            Transport::new("127.0.0.1".into(), port, false, None, false, None).unwrap(),
            Protocol::Socks5,
            Some("user".into()),
            Some("secret".into()),
        )
        .unwrap();
        let error = node.connect(&Target::new("target.invalid", 443)).await.err().unwrap();
        assert!(!error.to_string().contains("secret"));
        server.await.unwrap();
    }
}
