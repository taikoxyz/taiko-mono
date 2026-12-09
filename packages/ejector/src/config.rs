use std::path::PathBuf;

use alloy::{network::EthereumWallet, primitives::Address, signers::local::PrivateKeySigner};
use clap::{ArgAction, Parser};
use eyre::eyre;
use url::Url;

use crate::remote_signer::{RemoteSigner, TlsFiles};

#[derive(Parser, Debug, Clone)]
#[command(name = "ejector", version)]
pub struct Config {
    // Address of preconfWhitelist
    #[arg(long, env = "PRECONF_WHITELIST_ADDRESS")]
    pub preconf_whitelist_address: String,

    // L1 RPC http url
    #[arg(long, env = "L1_HTTP_URL", default_value = "http://localhost:8545")]
    pub l1_http_url: String,

    // L2 HTTP url
    #[arg(long, env = "L2_HTTP_URL", default_value = "http://localhost:8547")]
    pub l2_http_url: String,

    // Max time without L2 blocks before ejecting, in seconds
    #[arg(long, env = "EJECT_AFTER_SECONDS", default_value_t = 96u64)]
    pub eject_after_seconds: u64,

    // private key for sending L1 txs, must be set as an ejector on the preconf whitelist contract.
    // Set either this or all the REMOTE_SIGNER_* values.
    #[arg(long, env = "PRIVATE_KEY")]
    pub private_key: Option<String>,

    // https JSON-RPC endpoint of an op-signer that signs L1 txs with eth_signTransaction
    #[arg(long, env = "REMOTE_SIGNER_URL")]
    pub remote_signer_url: Option<Url>,

    // address the remote signer signs for, must be set as an ejector on the preconf whitelist
    #[arg(long, env = "REMOTE_SIGNER_ADDRESS")]
    pub remote_signer_address: Option<Address>,

    // PEM CA certificate(s) trusted for the remote signer's server certificate
    #[arg(long, env = "REMOTE_SIGNER_TLS_CA")]
    pub remote_signer_tls_ca: Option<PathBuf>,

    // PEM client certificate and key presented to the remote signer, read again for every call
    #[arg(long, env = "REMOTE_SIGNER_TLS_CERT")]
    pub remote_signer_tls_cert: Option<PathBuf>,

    #[arg(long, env = "REMOTE_SIGNER_TLS_KEY")]
    pub remote_signer_tls_key: Option<PathBuf>,

    // beacon client base URL
    #[arg(long, env = "BEACON_URL", default_value = "http://localhost:5052")]
    pub beacon_url: String,

    // handover slots
    #[arg(long, env = "HANDOVER_SLOTS", default_value_t = 4)]
    pub handover_slots: u64,

    // server port
    #[arg(long, env = "SERVER_PORT", default_value_t = 8080u64)]
    pub server_port: u64,

    // minimum number of operators to keep in the whitelist
    #[arg(long, env = "MIN_OPERATORS", default_value_t = 3u64)]
    pub min_operators: u64,

    // Address of L2 Anchor contract (for detecting re-anchoring).
    // Required when enable_reorg_ejection is true.
    #[arg(long, env = "ANCHOR_ADDRESS")]
    pub anchor_address: Option<String>,

    // minimum reorg depth (number of blocks replaced) required before we eject operators
    #[arg(long, env = "MIN_REORG_DEPTH_FOR_EJECT", default_value_t = 4usize)]
    pub min_reorg_depth_for_eject: usize,

    // toggle whether reorg-triggered ejection is enabled
    #[arg(long, env = "ENABLE_REORG_EJECTION", default_value_t = true, action = ArgAction::Set)]
    pub enable_reorg_ejection: bool,

    // list of preconfers that should be present
    #[arg(long, env = "PRECONFER_ADDRESSES")]
    pub preconfer_addresses: Option<String>,
}

impl Config {
    /// With a remote signer, this checks the signer answers before returning.
    pub async fn l1_signer(&self) -> eyre::Result<EthereumWallet> {
        match (
            &self.private_key,
            &self.remote_signer_url,
            self.remote_signer_address,
            &self.remote_signer_tls_ca,
            &self.remote_signer_tls_cert,
            &self.remote_signer_tls_key,
        ) {
            (Some(key), None, None, None, None, None) => {
                let signer: PrivateKeySigner =
                    key.parse().map_err(|_| eyre!("invalid PRIVATE_KEY"))?;
                Ok(signer.into())
            }
            (None, Some(_), Some(address), Some(_), Some(_), Some(_)) if address.is_zero() => {
                Err(eyre!("REMOTE_SIGNER_ADDRESS must not be the zero address"))
            }
            (None, Some(endpoint), Some(address), Some(ca), Some(cert), Some(key)) => {
                let tls = TlsFiles { ca: ca.clone(), cert: cert.clone(), key: key.clone() };
                Ok(RemoteSigner::connect(endpoint.clone(), address, tls).await?.into())
            }
            _ => Err(eyre!(
                "set either PRIVATE_KEY, or all of REMOTE_SIGNER_URL, REMOTE_SIGNER_ADDRESS, \
                 REMOTE_SIGNER_TLS_CA, REMOTE_SIGNER_TLS_CERT and REMOTE_SIGNER_TLS_KEY"
            )),
        }
    }
}

// tests
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn test_config_parsing() {
        let config = Config::parse_from([
            "ejector",
            "--preconf-whitelist-address",
            "0x1123",
            "--anchor-address",
            "0xABC",
            "--l1-http-url",
            "http://test-l1-rpc.com",
            "--l2-http-url",
            "http://test-l2.com",
            "--eject-after-seconds",
            "10",
            "--private-key",
            "0x1234",
            "--beacon-url",
            "http://test-beacon.com",
            "--handover-slots",
            "4",
            "--server-port",
            "8081",
            "--min-operators",
            "1",
            "--min-reorg-depth-for-eject",
            "5",
            "--enable-reorg-ejection",
            "false",
        ]);

        assert_eq!(config.preconf_whitelist_address, "0x1123");
        assert_eq!(config.anchor_address, Some("0xABC".to_string()));
        assert_eq!(config.l1_http_url, "http://test-l1-rpc.com");
        assert_eq!(config.eject_after_seconds, 10);
        assert_eq!(config.l2_http_url, "http://test-l2.com");
        assert_eq!(config.private_key.as_deref(), Some("0x1234"));
        assert_eq!(config.beacon_url, "http://test-beacon.com");
        assert_eq!(config.handover_slots, 4);
        assert_eq!(config.server_port, 8081);
        assert_eq!(config.min_operators, 1);
        assert_eq!(config.min_reorg_depth_for_eject, 5);
        assert!(!config.enable_reorg_ejection);
    }

    #[test]
    fn test_config_parsing_without_anchor_address() {
        // anchor_address is optional (only required when reorg ejection is enabled)
        let config = Config::parse_from([
            "ejector",
            "--preconf-whitelist-address",
            "0x1123",
            "--l1-http-url",
            "http://test-l1-rpc.com",
            "--l2-http-url",
            "http://test-l2.com",
            "--private-key",
            "0x1234",
            "--beacon-url",
            "http://test-beacon.com",
            "--enable-reorg-ejection",
            "false",
        ]);

        assert!(config.anchor_address.is_none());
        assert!(!config.enable_reorg_ejection);
    }

    #[test]
    fn test_config_parsing_http_only() {
        let config = Config::parse_from([
            "ejector",
            "--preconf-whitelist-address",
            "0x1123",
            "--anchor-address",
            "0xABC",
            "--l1-http-url",
            "http://test-l1-rpc.com",
            "--l2-http-url",
            "http://test-l2-rpc.com",
            "--private-key",
            "0x1234",
            "--beacon-url",
            "http://test-beacon.com",
        ]);

        assert_eq!(config.l1_http_url, "http://test-l1-rpc.com");
        assert_eq!(config.l2_http_url, "http://test-l2-rpc.com");
    }

    #[test]
    fn test_config_rejects_websocket_url_flags() {
        let result = Config::try_parse_from([
            "ejector",
            "--preconf-whitelist-address",
            "0x1123",
            "--l1-http-url",
            "http://test-l1-rpc.com",
            "--l2-http-url",
            "http://test-l2.com",
            "--private-key",
            "0x1234",
            "--beacon-url",
            "http://test-beacon.com",
            "--enable-reorg-ejection",
            "false",
            "--l1-ws-url",
            "ws://test-l1-rpc.com",
        ]);

        assert!(result.is_err());
    }

    const TEST_KEY: &str = "0xac0974bec39a17e36ba4a6b4d238ff944bacb478cbed5efcae784d7bf4f2ff80";

    fn config_with_signer(signer_args: &[&str]) -> Config {
        let mut args = vec!["ejector", "--preconf-whitelist-address", "0x1123"];
        args.extend_from_slice(signer_args);
        Config::parse_from(args)
    }

    #[tokio::test]
    async fn l1_signer_from_private_key() {
        let wallet = config_with_signer(&["--private-key", TEST_KEY])
            .l1_signer()
            .await
            .expect("private key config should be valid");

        assert_eq!(
            alloy::network::NetworkWallet::<alloy::network::Ethereum>::default_signer_address(
                &wallet
            ),
            alloy::primitives::address!("f39Fd6e51aad88F6F4ce6aB8827279cffFb92266")
        );
    }

    #[tokio::test]
    async fn l1_signer_rejects_both_neither_or_partial_signer_config() {
        let key: &[&str] = &["--private-key", TEST_KEY];
        let url: &[&str] = &["--remote-signer-url", "https://localhost:9"];
        let address: &[&str] =
            &["--remote-signer-address", "0x0000000000000000000000000000000000000042"];
        let ca: &[&str] = &["--remote-signer-tls-ca", "ca.crt"];
        let cert: &[&str] = &["--remote-signer-tls-cert", "tls.crt"];
        let tls_key: &[&str] = &["--remote-signer-tls-key", "tls.key"];
        let invalid: [Vec<&str>; 7] = [
            [key, url, address, ca, cert, tls_key].concat(),
            vec![],
            url.to_vec(),
            address.to_vec(),
            [url, address].concat(),
            [url, address, ca, cert].concat(),
            [key, ca].concat(),
        ];

        for args in invalid {
            let err = config_with_signer(&args).l1_signer().await.expect_err("must be rejected");
            assert!(err.to_string().starts_with("set either PRIVATE_KEY"), "{args:?}: {err}");
        }
    }

    #[tokio::test]
    async fn l1_signer_rejects_zero_remote_signer_address() {
        let args = [
            "--remote-signer-url",
            "https://localhost:9",
            "--remote-signer-address",
            "0x0000000000000000000000000000000000000000",
            "--remote-signer-tls-ca",
            "ca.crt",
            "--remote-signer-tls-cert",
            "tls.crt",
            "--remote-signer-tls-key",
            "tls.key",
        ];

        let err = config_with_signer(&args).l1_signer().await.expect_err("must be rejected");
        assert_eq!(err.to_string(), "REMOTE_SIGNER_ADDRESS must not be the zero address");
    }
}
