//! sluice-account: the account service. Listens on localhost; the gateway fronts it.
//!
//!   sluice-account                  run the service
//!   sluice-account backup <file>    write a consistent copy of the database
//!   sluice-account healthcheck      exit 0 when the running service answers
use std::sync::Arc;

use sluice_server::{account, env, limit::Limiter, mail::Mailer, store::Store};

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt().with_env_filter(env("RUST_LOG", "info")).init();
    let listen = env("ACCOUNT_LISTEN", "127.0.0.1:8081");
    let database = env("DATABASE_PATH", "sluice-accounts.db");
    let args: Vec<String> = std::env::args().skip(1).collect();
    match args.iter().map(String::as_str).collect::<Vec<_>>().as_slice() {
        ["backup", path] => {
            Store::open(&database)?.backup(path)?;
            println!("backed up {database} to {path}");
            return Ok(());
        }
        ["healthcheck"] => {
            let host = listen.replace("0.0.0.0", "127.0.0.1");
            let ok = reqwest::get(format!("http://{host}/v1/health")).await.is_ok_and(|r| r.status().is_success());
            std::process::exit(if ok { 0 } else { 1 });
        }
        [] => {}
        _ => anyhow::bail!("usage: sluice-account [backup <file> | healthcheck]"),
    }
    let service = Arc::new(account::Service {
        store: Store::open(&database)?,
        mailer: Mailer::from_env()?,
        limits: Limiter::default(),
        config: account::Config::from_env()?,
    });
    sluice_server::guard::seed(&service.store);
    account::spawn_sweeper(service.clone());
    let listener = tokio::net::TcpListener::bind(&listen).await?;
    tracing::info!("account service on http://{listen}");
    axum::serve(listener, account::router(service))
        .with_graceful_shutdown(async {
            let mut term = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()).expect("signal");
            tokio::select! { _ = tokio::signal::ctrl_c() => {}, _ = term.recv() => {} }
        })
        .await?;
    Ok(())
}
