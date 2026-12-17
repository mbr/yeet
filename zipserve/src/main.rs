//! Serves ZIP entries selected by a trusted reverse proxy.

use std::{fs, net::SocketAddr, path::Path};

use anyhow::Context;
use clap::Parser;
use tokio::{
    net::TcpListener,
    signal::unix::{SignalKind, signal},
};
use tokio_util::sync::CancellationToken;
use tracing_subscriber::EnvFilter;

mod archive;
mod config;
mod http;
mod unix;

/// Loads configuration and serves HTTP until interrupted or terminated.
#[tokio::main]
async fn main() -> anyhow::Result<()> {
    tracing_subscriber::fmt()
        .with_env_filter(
            EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info")),
        )
        .with_writer(std::io::stderr)
        .init();
    let args = config::Args::parse();
    let config = match args.config {
        Some(path) => {
            let text = fs::read_to_string(&path)
                .with_context(|| format!("cannot read configuration {}", path.display()))?;
            toml::from_str::<config::Config>(&text).context("invalid configuration")?
        }
        None => config::Config::default(),
    };
    let app = http::router(&config);
    let shutdown = CancellationToken::new();
    let mut terminate =
        signal(SignalKind::terminate()).context("cannot register SIGTERM handler")?;
    let mut interrupt =
        signal(SignalKind::interrupt()).context("cannot register SIGINT handler")?;
    let signal_token = shutdown.clone();
    tokio::spawn(async move {
        tokio::select! {
            _ = terminate.recv() => {},
            _ = interrupt.recv() => {},
        }
        tracing::info!("shutting down");
        signal_token.cancel();
    });
    if Path::new(&config.listen_address).is_absolute() {
        let listener = unix::bind(Path::new(&config.listen_address))
            .await
            .context("cannot bind Unix listener")?;
        tracing::info!(address = config.listen_address, "listening");
        axum::serve(listener, app)
            .with_graceful_shutdown(shutdown.cancelled_owned())
            .await?;
        fs::remove_file(&config.listen_address).context("cannot remove Unix socket")?;
    } else {
        let address: SocketAddr = config.listen_address.parse().context(
            "listen_address must be a TCP socket address or an absolute Unix socket path",
        )?;
        let listener = TcpListener::bind(address)
            .await
            .context("cannot bind TCP listener")?;
        tracing::info!(address = %listener.local_addr()?, "listening");
        axum::serve(listener, app)
            .with_graceful_shutdown(shutdown.cancelled_owned())
            .await?;
    }
    Ok(())
}
