//! SSH direct-tcpip channels with pinned keys or OpenSSH known_hosts validation.
use crate::{
    transport,
    util::{BoxStream, Target},
};
use anyhow::{anyhow, bail, Result};
use russh::{
    client,
    keys::key::PrivateKeyWithHashAlg,
    keys::{self, ssh_key},
};
use std::{collections::HashMap, sync::Arc, time::Duration};

#[derive(Clone, Debug)]
pub struct SshConfig {
    pub server: String,
    pub port: u16,
    username: String,
    password: Option<String>,
    private_key: Option<String>,
    host_key: Option<String>,
    known_hosts: Option<String>,
}
impl SshConfig {
    pub fn parse(server: String, port: u16, params: &mut HashMap<String, String>) -> Result<Self> {
        let config = Self {
            server,
            port,
            username: params
                .remove("username")
                .ok_or_else(|| anyhow!("SSH needs username"))?,
            password: params.remove("password"),
            private_key: params.remove("private-key"),
            host_key: params.remove("host-key"),
            known_hosts: params.remove("known-hosts"),
        };
        if config.password.is_none() && config.private_key.is_none() {
            bail!("SSH needs password or private-key");
        }
        Ok(config)
    }
    pub fn resolve_paths(&mut self, base: &std::path::Path) {
        for path in [&mut self.private_key, &mut self.known_hosts]
            .into_iter()
            .flatten()
        {
            if std::path::Path::new(path).is_relative() {
                *path = base.join(&*path).to_string_lossy().into_owned();
            }
        }
    }
    pub fn parts(&self) -> Vec<String> {
        let mut parts = vec![
            "ssh".into(),
            self.server.clone(),
            self.port.to_string(),
            format!("username={}", self.username),
        ];
        for (key, value) in [
            ("password", &self.password),
            ("private-key", &self.private_key),
            ("host-key", &self.host_key),
            ("known-hosts", &self.known_hosts),
        ] {
            if let Some(value) = value {
                parts.push(format!("{key}={value}"));
            }
        }
        parts
    }
    pub async fn connect(&self, target: &Target) -> Result<BoxStream> {
        tokio::time::timeout(Duration::from_secs(15), async {
            let wire = transport::dial_stream(&self.server, self.port).await?;
            // russh's Handle does not abort its driver, including blocked flushes.
            // Keep the cancellation owner outside russh from handshake through disposal.
            let cancelled = tokio_util::sync::CancellationToken::new();
            let guard = cancelled.clone().drop_guard();
            let wire = CancelledIo {
                wire,
                cancelled: Box::pin(cancelled.cancelled_owned()),
            };
            let client = VerifyHost(self.clone());
            let config = Arc::new(client::Config {
                nodelay: true,
                keepalive_interval: Some(Duration::from_secs(20)),
                ..Default::default()
            });
            let mut session = client::connect_stream(config, wire, client).await?;
            let authenticated = if let Some(path) = &self.private_key {
                let key = keys::load_secret_key(path, self.password.as_deref())?;
                session
                    .authenticate_publickey(
                        &self.username,
                        PrivateKeyWithHashAlg::new(
                            Arc::new(key),
                            session.best_supported_rsa_hash().await?.flatten(),
                        ),
                    )
                    .await?
                    .success()
            } else {
                session
                    .authenticate_password(
                        &self.username,
                        self.password.as_deref().unwrap_or_default(),
                    )
                    .await?
                    .success()
            };
            if !authenticated {
                return Err(crate::connection_failure::Failure::new(crate::connection_failure::Code::Authentication, crate::connection_failure::Stage::Node).error("SSH authentication failed"));
            }
            let channel = session
                .channel_open_direct_tcpip(
                    target.host_str(),
                    u32::from(target.port),
                    "127.0.0.1",
                    0,
                )
                .await.map_err(|error| {
                    use crate::connection_failure::{Code, Failure, Stage};
                    match error {
                        russh::Error::ChannelOpenFailure(russh::ChannelOpenFailure::ConnectFailed) => Failure::new(Code::Failed, Stage::Target).wrap(error),
                        russh::Error::ChannelOpenFailure(russh::ChannelOpenFailure::AdministrativelyProhibited) => Failure::new(Code::Denied, Stage::Target).wrap(error),
                        _ => crate::connection_failure::tag(error, Stage::Node, Code::Handshake),
                    }
                })?;
            Ok(crate::util::keep_stream(
                Box::new(channel.into_stream()),
                (session, guard),
            ))
        })
        .await
        .map_err(|elapsed| anyhow::Error::new(elapsed).context("SSH handshake timed out"))?
    }
}
struct VerifyHost(SshConfig);
impl client::Handler for VerifyHost {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        offered: &keys::PublicKeyOrCertificate,
    ) -> std::result::Result<bool, Self::Error> {
        // A host certificate is checked by the key it certifies, like a plain host key:
        // the pin and known_hosts name keys, not certificate authorities.
        let key = &offered.public_key();
        let config = &self.0;
        if let Some(pin) = &config.host_key {
            return Ok(pin == &key.fingerprint(ssh_key::HashAlg::Sha256).to_string());
        }
        let result = match &config.known_hosts {
            Some(path) => keys::check_known_hosts_path(&config.server, config.port, key, path),
            None => keys::check_known_hosts(&config.server, config.port, key),
        };
        Ok(result.unwrap_or(false))
    }
}

/// Wake even when russh is blocked inside transport IO, outside its message select.
struct CancelledIo {
    wire: BoxStream,
    cancelled: std::pin::Pin<Box<dyn std::future::Future<Output = ()> + Send>>,
}
impl CancelledIo {
    fn check(&mut self, cx: &mut std::task::Context<'_>) -> std::io::Result<()> {
        if self.cancelled.as_mut().poll(cx).is_ready() {
            Err(std::io::ErrorKind::ConnectionAborted.into())
        } else {
            Ok(())
        }
    }
}
impl tokio::io::AsyncRead for CancelledIo {
    fn poll_read(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &mut tokio::io::ReadBuf<'_>) -> std::task::Poll<std::io::Result<()>> {
        self.check(cx)?;
        std::pin::Pin::new(&mut self.wire).poll_read(cx, buf)
    }
}
impl tokio::io::AsyncWrite for CancelledIo {
    fn poll_write(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>, buf: &[u8]) -> std::task::Poll<std::io::Result<usize>> {
        self.check(cx)?;
        std::pin::Pin::new(&mut self.wire).poll_write(cx, buf)
    }
    fn poll_flush(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        self.check(cx)?;
        std::pin::Pin::new(&mut self.wire).poll_flush(cx)
    }
    fn poll_shutdown(mut self: std::pin::Pin<&mut Self>, cx: &mut std::task::Context<'_>) -> std::task::Poll<std::io::Result<()>> {
        self.check(cx)?;
        std::pin::Pin::new(&mut self.wire).poll_shutdown(cx)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use tokio::io::AsyncWriteExt;

    struct BlockedPeer(tokio::sync::mpsc::Sender<()>);
    impl russh::server::Handler for BlockedPeer {
        type Error = russh::Error;
        async fn auth_password(&mut self, _: &str, _: &str) -> Result<russh::server::Auth, Self::Error> {
            Ok(russh::server::Auth::Accept)
        }
        async fn channel_open_direct_tcpip(&mut self, _: russh::Channel<russh::server::Msg>, _: &str, _: u32, _: &str, _: u32, reply: russh::server::ChannelOpenHandle, _: &mut russh::server::Session) -> Result<(), Self::Error> {
            reply.accept().await;
            Ok(())
        }
        async fn data(&mut self, _: russh::ChannelId, _: &[u8], _: &mut russh::server::Session) -> Result<(), Self::Error> {
            let _ = self.0.send(()).await;
            std::future::pending().await
        }
    }

    #[tokio::test]
    async fn dropping_a_stream_cancels_a_driver_blocked_on_transport_write() {
        tokio::time::timeout(Duration::from_secs(5), async {
            let key = ssh_key::PrivateKey::from(ssh_key::private::Ed25519Keypair::from_seed(&rand::random()));
            let pin = key.public_key().fingerprint(ssh_key::HashAlg::Sha256).to_string();
            let config = Arc::new(russh::server::Config { keys: vec![key], ..Default::default() });
            let (wire, peer) = tokio::io::duplex(1024);
            let (observed, mut blocked) = tokio::sync::mpsc::channel(1);
            let server = tokio::spawn(async move {
                russh::server::run_stream(config, peer, BlockedPeer(observed)).await.unwrap().await
            });
            let (sentinel, released) = tokio::sync::oneshot::channel::<()>();
            let wire = crate::util::keep_stream(Box::new(wire), sentinel);
            let node = SshConfig { server: "memory.invalid".into(), port: 22, username: "user".into(), password: Some("secret".into()), private_key: None, host_key: Some(pin), known_hosts: None };
            let mut stream = transport::through(wire, node.connect(&Target::new("example.test", 443))).await.unwrap();
            stream.write_all(&[1; 16384]).await.unwrap();
            blocked.recv().await.unwrap();
            // The peer's handler is now stalled, so its transport no longer reads.
            assert!(tokio::time::timeout(Duration::from_millis(100), stream.write_all(&vec![2; 8 * 1024 * 1024])).await.is_err());
            drop(stream);
            released.await.unwrap_err();
            server.abort();
        }).await.expect("a blocked russh driver retained its transport");
    }

    #[tokio::test]
    async fn cancelling_a_handshake_releases_the_transport() {
        let (wire, _peer) = tokio::io::duplex(1024);
        let (sentinel, released) = tokio::sync::oneshot::channel::<()>();
        let wire = crate::util::keep_stream(Box::new(wire), sentinel);
        let node = SshConfig { server: "memory.invalid".into(), port: 22, username: "user".into(), password: Some("secret".into()), private_key: None, host_key: Some("unused".into()), known_hosts: None };
        assert!(tokio::time::timeout(Duration::from_millis(30), transport::through(wire, node.connect(&Target::new("example.test", 443)))).await.is_err());
        tokio::time::timeout(Duration::from_secs(1), released).await.unwrap().unwrap_err();
    }
}
