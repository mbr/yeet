//! Loads the service's TOML configuration.

use std::{num::NonZeroUsize, path::PathBuf};

use clap::Parser;
use serde::Deserialize;

/// Selects the optional configuration file.
#[derive(Debug, Parser)]
#[command(version, about)]
pub struct Args {
    /// Reads settings from this TOML file instead of using defaults.
    #[arg(long, env = "ZIPSERVE_CONFIG")]
    pub config: Option<PathBuf>,
}

/// Configures the listener and per-process resource limits.
#[derive(Debug, Deserialize)]
#[serde(default, deny_unknown_fields)]
pub struct Config {
    /// Selects a TCP socket address or an absolute Unix socket path.
    pub listen_address: String,
    /// Limits the number of simultaneous archive readers.
    pub max_concurrent_requests: NonZeroUsize,
    /// Limits the uncompressed size of an individual entry.
    pub max_entry_bytes: u64,
}

impl Default for Config {
    fn default() -> Self {
        Self {
            listen_address: "127.0.0.1:3000".into(),
            max_concurrent_requests: NonZeroUsize::new(16).expect("16 is nonzero"),
            max_entry_bytes: 1024 * 1024 * 1024,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::Config;

    /// Rejects misspelled settings and unusable concurrency limits.
    #[test]
    fn validates_configuration() {
        let defaults: Config = toml::from_str("").expect("default configuration");
        assert_eq!(defaults.listen_address, "127.0.0.1:3000");
        assert!(toml::from_str::<Config>("max_concurrent_requests = 0").is_err());
        assert!(toml::from_str::<Config>("listen_adress = '127.0.0.1:8080'").is_err());
    }
}
