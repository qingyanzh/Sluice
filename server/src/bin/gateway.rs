//! sluice-gateway: the public listener. Serves the website and DMGs and fronts the API.
//! Set TLS_CERT and TLS_KEY (PEM) to serve HTTPS directly.
use std::net::SocketAddr;

use sluice_server::{env, gateway};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt().with_env_filter(env("RUST_LOG", "info")).init();
    let listen: SocketAddr = env("GATEWAY_LISTEN", "0.0.0.0:8080").parse()?;
    let config = gateway::Config::from_env();
    tracing::info!(site = %config.site_dir.display(), upstream = %config.upstream, "gateway");
    let app = gateway::router(config).into_make_service_with_connect_info::<SocketAddr>();
    let (cert, key) = (env("TLS_CERT", ""), env("TLS_KEY", ""));
    if !cert.is_empty() && !key.is_empty() {
        let tls = axum_server::tls_rustls::RustlsConfig::from_pem_file(cert, key).await?;
        tracing::info!("gateway on https://{listen}");
        axum_server::bind_rustls(listen, tls).serve(app).await?;
    } else {
        tracing::info!("gateway on http://{listen} (put a TLS terminator in front, or set TLS_CERT and TLS_KEY)");
        let listener = tokio::net::TcpListener::bind(listen).await?;
        axum::serve(listener, app).await?;
    }
    Ok(())
}
