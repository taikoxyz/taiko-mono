//! Operator flags for the independent permissionless Etna lander.

use std::{path::PathBuf, time::Duration};

use alloy_primitives::Address;
use clap::Parser;
use lander::{
    Limits,
    blob::{MAX_LANDING_BLOBS, PAYLOAD_BYTES_PER_BLOB},
    config::{
        BatchPolicy, COMET_BLOCK_MAX_BYTES, LanderConfig, MAX_TIMEOUT_SECS, Timeouts,
        TxManagerConfig,
    },
    raiko2::Raiko2Config,
};
use url::Url;

use crate::flags::common::http_url;

/// Public RPC, transaction and proof arguments for `taiko-client lander`.
#[derive(Parser, Clone, Debug)]
pub struct LanderArgs {
    /// Public HTTP(S) L1 JSON-RPC endpoint, serving the required historical state.
    #[clap(long = "l1.http", env = "L1_HTTP", required = true, value_parser = http_url)]
    pub l1_http_endpoint: Url,
    /// Public HTTP(S) L2 execution JSON-RPC endpoint.
    #[clap(long = "l2.http", env = "L2_HTTP", required = true, value_parser = http_url)]
    pub l2_http_endpoint: Url,
    /// Authenticated Engine API endpoint used to verify forced transaction skips.
    #[clap(long="l2.auth",env="L2_AUTH",required=true,value_parser=http_url)]
    pub l2_auth_endpoint: Url,
    /// File containing the Engine API JWT secret.
    #[clap(long = "jwt.secret", env = "JWT_SECRET", required = true)]
    pub jwt_secret: PathBuf,
    /// Deadline of a forced singleton check, in seconds.
    #[clap(long="engine.timeout",env="LANDER_ENGINE_TIMEOUT",default_value_t=30,value_parser=clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub engine_timeout_secs: u64,
    /// HTTP(S) CometBFT RPC endpoint supplying blocks, commits and committee queries.
    #[clap(long = "comet.http", env = "LANDER_COMET_HTTP", required = true, value_parser = http_url)]
    pub comet_http_endpoint: Url,
    /// File containing the lander's hex-encoded signing key; never a CLI key value.
    #[clap(long = "signing-key", env = "LANDER_SIGNING_KEY", required = true)]
    pub signing_key: PathBuf,
    /// Existing chain-parameter TOML override, used for the same chain as the L2 RPC.
    #[clap(long = "chain-config", env = "LANDER_CHAIN_CONFIG")]
    pub chain_config: Option<PathBuf>,
    /// Maximum complete blocks per batch; batches also stay within the deployed Inbox's
    /// `maxBatchBlocks`, read at startup.
    #[clap(long = "max-blocks", env = "LANDER_MAX_BLOCKS", required = true, value_parser = positive_usize)]
    pub max_blocks: usize,
    /// Minimum complete blocks before submission; wait expiry or consensus may require earlier
    /// landing. At most the batch cap: `--max-blocks` and the Inbox's `maxBatchBlocks`, whichever
    /// is lower, checked at startup.
    #[clap(long = "min-blocks", env = "LANDER_MIN_BLOCKS", default_value_t = 1, value_parser = positive_usize)]
    pub min_blocks: usize,
    /// Maximum wait for a below-threshold batch, in seconds; positive and at most one hour.
    #[clap(long = "max-batch-wait", env = "LANDER_MAX_BATCH_WAIT", default_value_t = 30, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub max_batch_wait_secs: u64,
    /// Seconds before an unconfirmed landing is resubmitted with bumped fees.
    #[clap(long = "tx.resubmission-timeout", env = "LANDER_TX_RESUBMISSION_TIMEOUT", default_value_t = 48, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub resubmission_timeout_secs: u64,
    /// Seconds one landing may take from its first send until it is mined before the lander gives
    /// it up, rechecks its batch and sends again from the account's latest nonce.
    #[clap(long = "tx.send-timeout", env = "LANDER_TX_SEND_TIMEOUT", default_value_t = 600, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub send_timeout_secs: u64,
    /// Base URL of the main Raiko2 service proving Etna ranges with SGX. Without it the lander
    /// lands the dummy 0x00 proof.
    #[clap(long = "raiko2.url", env = "LANDER_RAIKO2_URL", value_parser = http_url, requires = "raiko2_sgx_verifier")]
    pub raiko2_url: Option<Url>,
    /// Raiko2 `x-api-key`, for a service with a submit ACL.
    #[clap(
        long = "raiko2.api-key",
        env = "LANDER_RAIKO2_API_KEY",
        hide_env_values = true,
        requires = "raiko2_url"
    )]
    pub raiko2_api_key: Option<String>,
    /// The most blocks Raiko2 proves in one range: the lower of the host's
    /// `[prover.etna].max_blocks` and the SGX backend's `--etna-max-blocks` (both default to 64).
    /// It caps batches with `--max-blocks` and the Inbox's `maxBatchBlocks`.
    #[clap(long = "raiko2.max-blocks", env = "LANDER_RAIKO2_MAX_BLOCKS", default_value_t = 64, value_parser = positive_usize, requires = "raiko2_url")]
    pub raiko2_max_blocks: usize,
    /// The SGX child verifier whose signature domain Raiko2's proofs use; not the Inbox's outer
    /// verifier.
    #[clap(
        long = "raiko2.sgx-verifier",
        env = "LANDER_RAIKO2_SGX_VERIFIER",
        requires = "raiko2_url"
    )]
    pub raiko2_sgx_verifier: Option<Address>,
    /// Deadline of each read-only RPC operation, in seconds.
    #[clap(long = "rpc.timeout", env = "LANDER_RPC_TIMEOUT", default_value_t = 30, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub rpc_timeout_secs: u64,
    /// Deadline of one proof, from submission to the completed Raiko2 task, in seconds.
    #[clap(long = "proof.timeout", env = "LANDER_PROOF_TIMEOUT", default_value_t = 300, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub proof_timeout_secs: u64,
    /// Idle, receipt and Raiko2 task polling and minimum retry interval, in milliseconds.
    #[clap(long = "poll.interval", env = "LANDER_POLL_INTERVAL", default_value_t = 1000, value_parser = clap::value_parser!(u64).range(1..=3_600_000))]
    pub poll_interval_ms: u64,
    /// Required canonical confirmations, counting the receipt's own block.
    #[clap(long = "confirmations", env = "LANDER_CONFIRMATIONS", default_value_t = 1, value_parser = clap::value_parser!(u64).range(1..))]
    pub confirmations: u64,
    /// Land exactly one batch ending at this L2 height, then exit 0 once it is confirmed, as any
    /// landing is. Waits while the decided tip is below it, without the batch collection wait.
    /// Exits nonzero when the latest checkpoint is, or becomes, at or above it, or when it lies
    /// more than the batch cap above that checkpoint. A one-shot command, so it has no
    /// environment variable.
    #[clap(long = "land-to", value_name = "HEIGHT", value_parser = clap::value_parser!(u64).range(1..))]
    pub land_to: Option<u64>,
}

impl LanderArgs {
    /// Build and validate the shared runtime configuration before accessing any endpoint.
    ///
    /// The compressed payload fills at most six blobs (`MAX_LANDING_BLOBS`); each message is
    /// bounded by the CometBFT block size, and the decompressed list by the lesser of the fixed
    /// 64 MiB protocol ceiling and that size times the block cap: `--max-blocks`, lowered to
    /// `--raiko2.max-blocks` with Raiko2.
    pub fn config(&self) -> lander::Result<LanderConfig> {
        let max_blocks = match self.raiko2_url {
            Some(_) => self.max_blocks.min(self.raiko2_max_blocks),
            None => self.max_blocks,
        };
        let max_decompressed_bytes = COMET_BLOCK_MAX_BYTES
            .checked_mul(max_blocks)
            .ok_or_else(|| {
                lander::LanderError::Configuration(
                    "decompressed batch capacity overflows usize".into(),
                )
            })?
            .min(lander::codec::MAX_DECOMPRESSED_BYTES);
        let rpc_timeout = Duration::from_secs(self.rpc_timeout_secs);
        let poll_interval = Duration::from_millis(self.poll_interval_ms);
        let config = LanderConfig {
            l1_http: self.l1_http_endpoint.clone(),
            l2_http: self.l2_http_endpoint.clone(),
            l2_auth: self.l2_auth_endpoint.clone(),
            jwt_secret: self.jwt_secret.clone(),
            comet_http: self.comet_http_endpoint.clone(),
            signing_key: self.signing_key.clone(),
            chain_config: self.chain_config.clone(),
            limits: Limits {
                max_blocks,
                max_blobs: MAX_LANDING_BLOBS,
                max_payload_bytes: MAX_LANDING_BLOBS * PAYLOAD_BYTES_PER_BLOB,
                max_message_bytes: COMET_BLOCK_MAX_BYTES,
                max_decompressed_bytes,
            },
            batch_policy: BatchPolicy {
                min_blocks: self.min_blocks,
                max_wait: Duration::from_secs(self.max_batch_wait_secs),
            },
            tx: TxManagerConfig {
                network_timeout: rpc_timeout,
                resubmission_timeout: Duration::from_secs(self.resubmission_timeout_secs),
                tx_send_timeout: Duration::from_secs(self.send_timeout_secs),
                receipt_query_interval: poll_interval,
                ..TxManagerConfig::default()
            },
            confirmations: self.confirmations,
            raiko2: self.raiko2_url.clone().map(|url| Raiko2Config {
                url,
                api_key: self.raiko2_api_key.clone(),
                sgx_verifier: self.raiko2_sgx_verifier.unwrap_or_default(),
                poll_interval,
                request_timeout: rpc_timeout,
            }),
            timeouts: Timeouts {
                rpc: rpc_timeout,
                engine: Duration::from_secs(self.engine_timeout_secs),
                proof: Duration::from_secs(self.proof_timeout_secs),
            },
            poll_interval,
            land_to: self.land_to,
        };
        config.validate()?;
        Ok(config)
    }
}

/// Parse a nonzero batch limit.
fn positive_usize(value: &str) -> Result<usize, String> {
    value
        .parse::<usize>()
        .ok()
        .filter(|v| *v > 0)
        .ok_or_else(|| "value must be a positive usize".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        cli::{Cli, Commands},
        commands::lander::LanderSubCommand,
        flags::test_env::{ENV_LOCK, EnvGuard},
    };
    use clap::{Parser, error::ErrorKind};

    fn clear_env() -> Vec<EnvGuard> {
        [
            "L1_HTTP",
            "L2_HTTP",
            "LANDER_COMET_HTTP",
            "LANDER_SIGNING_KEY",
            "LANDER_CHAIN_CONFIG",
            "LANDER_MAX_BLOCKS",
            "LANDER_MIN_BLOCKS",
            "LANDER_MAX_BATCH_WAIT",
            "LANDER_TX_RESUBMISSION_TIMEOUT",
            "LANDER_TX_SEND_TIMEOUT",
            "LANDER_RAIKO2_URL",
            "LANDER_RAIKO2_API_KEY",
            "LANDER_RAIKO2_SGX_VERIFIER",
            "LANDER_RAIKO2_MAX_BLOCKS",
            "LANDER_RPC_TIMEOUT",
            "LANDER_PROOF_TIMEOUT",
            "LANDER_POLL_INTERVAL",
            "LANDER_CONFIRMATIONS",
            "L2_AUTH",
            "JWT_SECRET",
        ]
        .into_iter()
        .map(EnvGuard::unset)
        .collect()
    }

    fn argv() -> Vec<&'static str> {
        vec![
            "taiko-client",
            "lander",
            "--l1.http",
            "http://l1:8545",
            "--l2.http",
            "http://l2:8545",
            "--l2.auth",
            "http://l2:8551",
            "--jwt.secret",
            "/jwt.hex",
            "--comet.http",
            "http://comet:26657",
            "--signing-key",
            "/key.hex",
            "--max-blocks",
            "16",
        ]
    }

    fn parse(argv: Vec<&str>) -> Result<LanderSubCommand, clap::Error> {
        match Cli::try_parse_from(argv)?.subcommand {
            Commands::Lander(cmd) => Ok(*cmd),
            other => panic!("expected lander, got {other:?}"),
        }
    }

    #[test]
    fn rejects_unknown_flags() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let mut args = argv();
        args.extend(["--no-such-flag", "1"]);
        assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::UnknownArgument);
    }

    #[test]
    fn accepts_required_public_and_authenticated_engine_endpoints() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let cmd = parse(argv()).unwrap();
        let c = cmd.lander_flags.config().unwrap();
        assert_eq!(c.limits.max_blocks, 16);
        assert_eq!(c.timeouts, Timeouts::default());
        assert_eq!(c.batch_policy.min_blocks, 1);
        assert_eq!(c.batch_policy.max_wait, Duration::from_secs(30));
        assert_eq!(c.raiko2, None);
        assert_eq!(c.confirmations, 1);
        assert_eq!(c.tx.resubmission_timeout, Duration::from_secs(48));
        assert_eq!(c.tx.tx_send_timeout, Duration::from_secs(600));
        assert_eq!(c.tx.receipt_query_interval, Duration::from_secs(1));
    }

    #[test]
    fn raiko2_needs_its_sgx_verifier_and_maps_into_the_proof_config() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let mut args = argv();
        args.extend(["--raiko2.url", "http://raiko2:8080"]);
        assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::MissingRequiredArgument);
        let mut args = argv();
        args.extend(["--raiko2.sgx-verifier", "0x3fCCb9707677c88B0229A3Aa8A639f6791408989"]);
        assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::MissingRequiredArgument);
        let _key = EnvGuard::set("LANDER_RAIKO2_API_KEY", "secret");
        let mut args = argv();
        args.extend([
            "--raiko2.url",
            "http://raiko2:8080",
            "--raiko2.sgx-verifier",
            "0x3fCCb9707677c88B0229A3Aa8A639f6791408989",
            "--proof.timeout",
            "600",
        ]);
        let c = parse(args).unwrap().lander_flags.config().unwrap();
        let raiko2 = c.raiko2.unwrap();
        assert_eq!(raiko2.url.as_str(), "http://raiko2:8080/");
        assert_eq!(raiko2.api_key.as_deref(), Some("secret"));
        assert_eq!(
            raiko2.sgx_verifier,
            "0x3fCCb9707677c88B0229A3Aa8A639f6791408989".parse::<Address>().unwrap()
        );
        assert_eq!(c.timeouts.proof, Duration::from_secs(600));
        // Raiko2's block limit, 64 by default, caps the batch below `--max-blocks`.
        let mut args = argv();
        let i = args.iter().position(|v| *v == "--max-blocks").unwrap();
        args[i + 1] = "120";
        args.extend([
            "--raiko2.url",
            "http://raiko2:8080",
            "--raiko2.sgx-verifier",
            "0x3fCCb9707677c88B0229A3Aa8A639f6791408989",
        ]);
        assert_eq!(
            parse(args.clone()).unwrap().lander_flags.config().unwrap().limits.max_blocks,
            64
        );
        args.extend(["--raiko2.max-blocks", "100"]);
        assert_eq!(parse(args).unwrap().lander_flags.config().unwrap().limits.max_blocks, 100);
        let mut args = argv();
        args.extend(["--raiko2.max-blocks", "100"]);
        assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::MissingRequiredArgument);
    }

    #[test]
    fn requires_engine_and_jwt_and_bounds_engine_timeout() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for flag in ["--l2.auth", "--jwt.secret"] {
            let mut args = argv();
            let i = args.iter().position(|arg| *arg == flag).unwrap();
            args.drain(i..i + 2);
            assert!(parse(args).is_err());
        }
        for value in ["0", "3601"] {
            let mut args = argv();
            args.extend(["--engine.timeout", value]);
            assert!(parse(args).is_err());
        }
    }

    #[test]
    fn derives_codec_limits_from_blobs_and_the_comet_block_size() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let c = parse(argv()).unwrap().lander_flags.config().unwrap();
        assert_eq!(c.limits.max_payload_bytes, 6 * 130_044);
        // The fixed CometBFT block size bounds each message; 16 blocks of it stay below the
        // 64 MiB protocol ceiling.
        assert_eq!(c.limits.max_message_bytes, 2_097_152);
        assert_eq!(c.limits.max_decompressed_bytes, 16 * 2_097_152);
        assert!(c.limits.max_decompressed_bytes < lander::codec::MAX_DECOMPRESSED_BYTES);
        let mut args = argv();
        let i = args.iter().position(|v| *v == "--max-blocks").unwrap();
        args[i + 1] = "1";
        let one = parse(args).unwrap().lander_flags.config().expect("a one-block batch is valid");
        assert_eq!(one.limits.max_blocks, 1);
        assert_eq!(one.limits.max_decompressed_bytes, 2_097_152);
    }

    #[test]
    fn blobs_per_landing_are_fixed_and_not_a_flag() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let c = parse(argv()).unwrap().lander_flags.config().unwrap();
        assert_eq!(c.limits.max_blobs, lander::blob::MAX_LANDING_BLOBS);
        assert_eq!(c.limits.max_payload_bytes, 6 * 130_044);
        let mut args = argv();
        args.extend(["--max-blobs", "6"]);
        assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::UnknownArgument);
    }

    #[test]
    fn rejects_decompressed_capacity_overflow() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let mut args = argv();
        let i = args.iter().position(|v| *v == "--max-blocks").unwrap();
        let max = usize::MAX.to_string();
        args[i + 1] = &max;
        assert!(parse(args).unwrap().lander_flags.config().is_err());
    }

    #[test]
    fn accepts_batching_threshold_and_wait_options() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let mut args = argv();
        args.extend(["--min-blocks", "8", "--max-batch-wait", "60"]);
        let command = parse(args).unwrap();
        let config = command.lander_flags.config().unwrap();
        assert_eq!(config.batch_policy.min_blocks, 8);
        assert_eq!(config.batch_policy.max_wait, Duration::from_secs(60));
    }

    #[test]
    fn reads_batch_policy_from_environment_and_allows_cli_overrides() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let _minimum = EnvGuard::set("LANDER_MIN_BLOCKS", "6");
        let _wait = EnvGuard::set("LANDER_MAX_BATCH_WAIT", "120");
        let config = parse(argv()).unwrap().lander_flags.config().unwrap();
        assert_eq!(config.batch_policy.min_blocks, 6);
        assert_eq!(config.batch_policy.max_wait, Duration::from_secs(120));
        let mut args = argv();
        args.extend(["--min-blocks", "16", "--max-batch-wait", "3600"]);
        let config = parse(args).unwrap().lander_flags.config().unwrap();
        assert_eq!(config.batch_policy.min_blocks, 16);
        assert_eq!(config.batch_policy.max_wait, Duration::from_secs(3600));
    }

    #[test]
    fn rejects_invalid_batch_policy_environment_values() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for (name, value) in [
            ("LANDER_MIN_BLOCKS", "0"),
            ("LANDER_MAX_BATCH_WAIT", "0"),
            ("LANDER_MAX_BATCH_WAIT", "3601"),
        ] {
            let _value = EnvGuard::set(name, value);
            let error = parse(argv()).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::ValueValidation, "{name}={value}: {error}");
        }
    }

    #[test]
    fn rejects_invalid_batching_option_values() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for (flag, value) in [
            ("--min-blocks", "0"),
            ("--min-blocks", "-1"),
            ("--min-blocks", "1.5"),
            ("--min-blocks", "18446744073709551616"),
            ("--max-batch-wait", "0"),
            ("--max-batch-wait", "-1"),
            ("--max-batch-wait", "3601"),
            ("--max-batch-wait", "1.5"),
        ] {
            let mut args = argv();
            let option = format!("{flag}={value}");
            args.push(&option);
            let error = parse(args).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::ValueValidation, "{flag}={value}: {error}");
        }
    }

    #[test]
    fn land_to_is_an_optional_positive_height_set_only_on_the_command_line() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let _ignored = EnvGuard::set("LANDER_LAND_TO", "12");
        assert_eq!(parse(argv()).unwrap().lander_flags.config().unwrap().land_to, None);
        let mut args = argv();
        args.extend(["--land-to", "12"]);
        assert_eq!(parse(args).unwrap().lander_flags.config().unwrap().land_to, Some(12));
        for value in ["0", "-1", "1.5"] {
            let mut args = argv();
            let option = format!("--land-to={value}");
            args.push(&option);
            let error = parse(args).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::ValueValidation, "--land-to={value}: {error}");
        }
    }

    #[test]
    fn rejects_batching_threshold_above_maximum_blocks() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let mut args = argv();
        args.extend(["--min-blocks", "17"]);
        let command = parse(args).unwrap();
        assert!(command.lander_flags.config().is_err());
    }

    #[test]
    fn requires_every_endpoint_key_and_batch_argument() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for flag in ["--l1.http", "--l2.http", "--comet.http", "--signing-key", "--max-blocks"] {
            let mut args = argv();
            let i = args.iter().position(|v| *v == flag).unwrap();
            args.drain(i..i + 2);
            let e = parse(args).unwrap_err();
            assert_eq!(e.kind(), ErrorKind::MissingRequiredArgument, "{flag}: {e}");
            assert!(e.to_string().contains(flag));
        }
    }

    #[test]
    fn rejects_bad_limits_deadlines_and_confirmations() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for (flag, value) in [
            ("--max-blocks", "0"),
            ("--rpc.timeout", "0"),
            ("--proof.timeout", "0"),
            ("--tx.resubmission-timeout", "0"),
            ("--tx.send-timeout", "0"),
            ("--poll.interval", "0"),
            ("--confirmations", "0"),
            ("--rpc.timeout", "3601"),
            ("--raiko2.sgx-verifier", "0x12"),
        ] {
            let mut args = argv();
            if let Some(i) = args.iter().position(|v| *v == flag) {
                args[i + 1] = value;
            } else {
                args.extend([flag, value]);
            }
            let e = parse(args).unwrap_err();
            assert_eq!(e.kind(), ErrorKind::ValueValidation, "{flag}: {e}");
        }
    }

    #[test]
    fn rejects_unsupported_endpoint_schemes() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        for flag in ["--l1.http", "--l2.http", "--comet.http", "--raiko2.url"] {
            let mut args = argv();
            if let Some(i) = args.iter().position(|v| *v == flag) {
                args[i + 1] = "ws://example/rpc";
            } else {
                args.extend([flag, "ws://example/rpc"]);
            }
            assert_eq!(parse(args).unwrap_err().kind(), ErrorKind::ValueValidation);
        }
    }

    #[test]
    fn abci_still_requires_engine_and_jwt_arguments() {
        let _lock = ENV_LOCK.lock().unwrap();
        let _clear = clear_env();
        let e = Cli::try_parse_from([
            "taiko-client",
            "abci",
            "--l1.http",
            "http://l1",
            "--l2.http",
            "http://l2",
            "--data-dir",
            "/abci",
        ])
        .unwrap_err();
        assert_eq!(e.kind(), ErrorKind::MissingRequiredArgument);
        assert!(e.to_string().contains("--l2.auth"));
        assert!(e.to_string().contains("--jwt.secret"));
    }
}
