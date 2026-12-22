//! Operator flags for the independent permissionless Etna lander.

use std::{path::PathBuf, time::Duration};

use clap::Parser;
use lander::{raiko2::Raiko2Config, runner::RunnerConfig, tx::TxManagerConfig};
use url::Url;

use crate::flags::common::http_url;

/// The longest configurable wait or deadline, in seconds.
const MAX_TIMEOUT_SECS: u64 = 3_600;

/// Public RPC, transaction and proof arguments for `taiko-client lander`.
#[derive(Parser, Clone, Debug)]
pub struct LanderArgs {
    /// HTTP(S) JSON-RPC endpoint of the operator's own L1 node.
    #[clap(long = "l1.http", env = "L1_HTTP", required = true, value_parser = http_url)]
    pub l1_http_endpoint: Url,
    /// HTTP(S) L2 execution JSON-RPC endpoint; only its chain id is read.
    #[clap(long = "l2.http", env = "L2_HTTP", required = true, value_parser = http_url)]
    pub l2_http_endpoint: Url,
    /// HTTP(S) RPC endpoint of the operator's own CometBFT node, which supplies the decided
    /// blocks.
    #[clap(long = "comet.http", env = "LANDER_COMET_HTTP", required = true, value_parser = http_url)]
    pub comet_http_endpoint: Url,
    /// File containing the lander's hex-encoded signing key; never a CLI key value.
    #[clap(long = "signing-key", env = "LANDER_SIGNING_KEY", required = true)]
    pub signing_key: PathBuf,
    /// Existing chain-parameter TOML override, used for the same chain as the L2 RPC.
    #[clap(long = "chain-config", env = "LANDER_CHAIN_CONFIG")]
    pub chain_config: Option<PathBuf>,
    /// Maximum blocks per batch; batches also stay within the Inbox's `maxBatchBlocks`.
    #[clap(long = "max-blocks", env = "LANDER_MAX_BLOCKS", required = true, value_parser = positive_usize)]
    pub max_blocks: usize,
    /// Decided blocks above the checkpoint that start a batch before `--max-batch-wait` expires.
    /// At most the batch cap: `--max-blocks` and the Inbox's `maxBatchBlocks`, whichever is
    /// lower, checked at startup.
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
    #[clap(long = "raiko2.url", env = "LANDER_RAIKO2_URL", value_parser = http_url)]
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
    /// Land at most one batch ending at this L2 height, then exit 0 once a landing that ended
    /// there is confirmed on the checkpoint's chain of landings, whoever sent it and whenever,
    /// even before the run or with a later landing past it. Waits while the decided tip is below
    /// it, without the batch collection wait. Exits nonzero when the checkpoint passes it with no
    /// landing ending there, or lies more than the batch cap below it. A one-shot command, so it
    /// has no environment variable.
    #[clap(long = "land-to", value_name = "HEIGHT", value_parser = clap::value_parser!(u64).range(1..))]
    pub land_to: Option<u64>,
}

impl LanderArgs {
    /// The most blocks one batch holds, the lower of the lander's and Raiko2's limits.
    pub fn max_blocks(&self) -> usize {
        match self.raiko2_url {
            Some(_) => self.max_blocks.min(self.raiko2_max_blocks),
            None => self.max_blocks,
        }
    }

    /// The deadline of one read-only RPC.
    pub fn rpc_timeout(&self) -> Duration {
        Duration::from_secs(self.rpc_timeout_secs)
    }

    /// The polling and minimum retry interval.
    pub fn poll_interval(&self) -> Duration {
        Duration::from_millis(self.poll_interval_ms)
    }

    /// The runner's thresholds and deadlines.
    pub fn runner(&self) -> RunnerConfig {
        RunnerConfig {
            min_blocks: self.min_blocks,
            max_wait: Duration::from_secs(self.max_batch_wait_secs),
            poll_interval: self.poll_interval(),
            proof_timeout: Duration::from_secs(self.proof_timeout_secs),
            confirmations: self.confirmations,
        }
    }

    /// The transaction manager's fee and deadline policy.
    pub fn tx(&self) -> TxManagerConfig {
        TxManagerConfig {
            network_timeout: self.rpc_timeout(),
            resubmission_timeout: Duration::from_secs(self.resubmission_timeout_secs),
            tx_send_timeout: Duration::from_secs(self.send_timeout_secs),
            receipt_query_interval: self.poll_interval(),
            ..TxManagerConfig::default()
        }
    }

    /// The Raiko2 service to prove with; `None` lands dummy proofs.
    pub fn raiko2(&self) -> Option<Raiko2Config> {
        Some(Raiko2Config {
            url: self.raiko2_url.clone()?,
            api_key: self.raiko2_api_key.clone(),
            poll_interval: self.poll_interval(),
            request_timeout: self.rpc_timeout(),
        })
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
    use clap::error::ErrorKind;

    fn parse(extra: &[&str]) -> Result<LanderArgs, clap::Error> {
        let required = [
            "lander",
            "--l1.http=http://l1:8545",
            "--l2.http=http://l2:8545",
            "--comet.http=http://comet:26657",
            "--signing-key=/key.hex",
            "--max-blocks=120",
        ];
        LanderArgs::try_parse_from(required.iter().chain(extra))
    }

    #[test]
    fn flags_map_onto_the_runner_and_transaction_configs() {
        let secs = Duration::from_secs;
        // Extra flags, then the threshold, batch wait, poll interval, proof deadline,
        // confirmations, resubmission and send timeouts and RPC deadline.
        for (extra, expected) in [
            (&[][..], (1, secs(30), secs(1), secs(300), 1, secs(48), secs(600), secs(30))),
            (
                &[
                    "--min-blocks=8",
                    "--max-batch-wait=60",
                    "--poll.interval=2000",
                    "--proof.timeout=900",
                    "--confirmations=3",
                    "--tx.resubmission-timeout=24",
                    "--tx.send-timeout=120",
                    "--rpc.timeout=5",
                ],
                (8, secs(60), secs(2), secs(900), 3, secs(24), secs(120), secs(5)),
            ),
        ] {
            let args = parse(extra).unwrap();
            let (runner, tx) = (args.runner(), args.tx());
            assert_eq!(
                (
                    runner.min_blocks,
                    runner.max_wait,
                    runner.poll_interval,
                    runner.proof_timeout,
                    runner.confirmations,
                    tx.resubmission_timeout,
                    tx.tx_send_timeout,
                    tx.network_timeout,
                ),
                expected
            );
            assert_eq!(tx.receipt_query_interval, runner.poll_interval);
            assert_eq!((args.max_blocks(), args.raiko2(), args.land_to), (120, None, None));
        }
    }

    #[test]
    fn raiko2_flags_require_its_url_and_cap_the_batch() {
        let url = "--raiko2.url=http://raiko2:8080";
        for extra in ["--raiko2.api-key=k", "--raiko2.max-blocks=100"] {
            let error = parse(&[extra]).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::MissingRequiredArgument, "{extra}");
        }
        for (extra, max_blocks) in [
            (None, 64),
            (Some("--raiko2.max-blocks=100"), 100),
            (Some("--raiko2.max-blocks=200"), 120),
        ] {
            let mut flags = vec![url, "--raiko2.api-key=secret", "--rpc.timeout=5"];
            flags.extend(extra);
            let args = parse(&flags).unwrap();
            assert_eq!(args.max_blocks(), max_blocks);
            assert_eq!(
                args.raiko2(),
                Some(Raiko2Config {
                    url: "http://raiko2:8080".parse().unwrap(),
                    api_key: Some("secret".into()),
                    poll_interval: Duration::from_secs(1),
                    request_timeout: Duration::from_secs(5),
                })
            );
        }
    }

    #[test]
    fn land_to_is_an_optional_positive_height() {
        assert_eq!(parse(&["--land-to=12"]).unwrap().land_to, Some(12));
        for value in ["0", "-1", "1.5"] {
            let error = parse(&[&format!("--land-to={value}")]).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::ValueValidation, "{value}");
        }
    }
}
