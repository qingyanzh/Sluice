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
                bail!("SSH authentication failed");
            }
            let channel = session
                .channel_open_direct_tcpip(
                    target.host_str(),
                    u32::from(target.port),
                    "127.0.0.1",
                    0,
                )
                .await?;
            Ok(crate::util::keep_stream(
                Box::new(channel.into_stream()),
                session,
            ))
        })
        .await
        .map_err(|_| anyhow!("SSH handshake timed out"))?
    }
}
struct VerifyHost(SshConfig);
impl client::Handler for VerifyHost {
    type Error = russh::Error;
    async fn check_server_key(
        &mut self,
        key: &ssh_key::PublicKey,
    ) -> std::result::Result<bool, Self::Error> {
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
