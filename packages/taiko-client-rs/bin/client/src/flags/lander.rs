//! Operator flags for the independent permissionless Etna lander.

use std::{path::PathBuf, time::Duration};

use alloy_primitives::Address;
use clap::{ArgGroup, Args, Parser};
use lander::{
    raiko2::Raiko2Config, remote_signer::TlsFiles, runner::RunnerConfig, tx::TxManagerConfig,
};
use url::Url;

use crate::flags::common::http_url;

/// The longest configurable wait or deadline, in seconds.
const MAX_TIMEOUT_SECS: u64 = 3_600;

/// Public RPC, transaction and proof arguments for `taiko-client lander`.
#[derive(Parser, Clone, Debug)]
#[clap(group(ArgGroup::new("signer").args(["signing_key", "signer_url"]).required(true)))]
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
    /// File containing the lander's hex-encoded signing key; never a CLI key value. Give either it
    /// or all `--signer.*` flags.
    #[clap(long = "signing-key", env = "LANDER_SIGNING_KEY")]
    pub signing_key: Option<PathBuf>,
    /// The remote signer that signs instead of `--signing-key`.
    #[command(flatten)]
    pub remote_signer: Option<RemoteSignerArgs>,
    /// Existing chain-parameter TOML override, used for the same chain as the L2 RPC.
    #[clap(long = "chain-config", env = "LANDER_CHAIN_CONFIG")]
    pub chain_config: Option<PathBuf>,
    /// Maximum blocks per batch; batches also stay within the Inbox's `maxBatchBlocks`.
    #[clap(long = "max-blocks", env = "LANDER_MAX_BLOCKS", required = true, value_parser = positive_usize)]
    pub max_blocks: usize,
    /// Decided blocks above the checkpoint that start a batch before `--max-batch-wait` expires;
    /// at most `--max-blocks` and the Inbox's `maxBatchBlocks`.
    #[clap(long = "min-blocks", env = "LANDER_MIN_BLOCKS", required = true, value_parser = positive_usize)]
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
    /// Base URL of the main Raiko2 service, which must prove Etna ranges with SGX and, unless
    /// `--raiko2.sgx-only` is set, SP1. Without it the lander lands the dummy 0x00 proof.
    #[clap(long = "raiko2.url", env = "LANDER_RAIKO2_URL", value_parser = http_url)]
    pub raiko2_url: Option<Url>,
    /// Land each batch with an SGX proof only, for an Inbox whose verifier does not require an SP1
    /// proof.
    #[clap(long = "raiko2.sgx-only", env = "LANDER_RAIKO2_SGX_ONLY", requires = "raiko2_url")]
    pub raiko2_sgx_only: bool,
    /// Raiko2 `x-api-key`, for a service with a submit ACL.
    #[clap(
        long = "raiko2.api-key",
        env = "LANDER_RAIKO2_API_KEY",
        hide_env_values = true,
        requires = "raiko2_url"
    )]
    pub raiko2_api_key: Option<String>,
    /// Optional Raiko2 client identity, independent of the transaction signer.
    #[command(flatten)]
    pub raiko2_tls: Option<Raiko2TlsArgs>,
    /// The most blocks Raiko2 proves in one range: the lowest of the host's
    /// `[prover.etna].max_blocks`, the SGX backend's `--etna-max-blocks` (both default to 64) and
    /// the SP1 prover's limit, if SP1 is used. It caps batches with `--max-blocks` and the Inbox's
    /// `maxBatchBlocks`.
    #[clap(long = "raiko2.max-blocks", env = "LANDER_RAIKO2_MAX_BLOCKS", default_value_t = 64, value_parser = positive_usize, requires = "raiko2_url")]
    pub raiko2_max_blocks: usize,
    /// Deadline of each read-only RPC operation, in seconds.
    #[clap(long = "rpc.timeout", env = "LANDER_RPC_TIMEOUT", default_value_t = 30, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub rpc_timeout_secs: u64,
    /// Deadline of one batch's proofs, from submission until every Raiko2 task completes, in
    /// seconds.
    #[clap(long = "proof.timeout", env = "LANDER_PROOF_TIMEOUT", default_value_t = 300, value_parser = clap::value_parser!(u64).range(1..=MAX_TIMEOUT_SECS))]
    pub proof_timeout_secs: u64,
    /// Idle, receipt and Raiko2 task polling and minimum retry interval, in milliseconds.
    #[clap(long = "poll.interval", env = "LANDER_POLL_INTERVAL", default_value_t = 1000, value_parser = clap::value_parser!(u64).range(1..=3_600_000))]
    pub poll_interval_ms: u64,
}

/// Mutual TLS to an HTTPS Raiko2 service. All three PEM files are read at startup.
#[derive(Args, Clone, Debug)]
#[group(requires_all = ["raiko2_url", "raiko2_tls_ca", "raiko2_tls_cert", "raiko2_tls_key"])]
pub struct Raiko2TlsArgs {
    /// The only CA certificates trusted for the Raiko2 server.
    #[clap(long = "raiko2.tls.ca", env = "LANDER_RAIKO2_TLS_CA", required = false)]
    pub raiko2_tls_ca: PathBuf,
    /// Client certificate chain for Raiko2.
    #[clap(long = "raiko2.tls.cert", env = "LANDER_RAIKO2_TLS_CERT", required = false)]
    pub raiko2_tls_cert: PathBuf,
    /// Private key for the Raiko2 client certificate.
    #[clap(long = "raiko2.tls.key", env = "LANDER_RAIKO2_TLS_KEY", required = false)]
    pub raiko2_tls_key: PathBuf,
}

/// An op-signer that holds the landing key; its flags are only valid together.
#[derive(Args, Clone, Debug)]
#[group(requires_all = [
    "signer_url", "signer_address", "signer_tls_ca", "signer_tls_cert", "signer_tls_key",
])]
pub struct RemoteSignerArgs {
    /// HTTPS JSON-RPC endpoint of the op-signer that signs the landings.
    #[clap(long = "signer.url", env = "LANDER_SIGNER_URL", required = false, value_parser = https_url)]
    pub signer_url: Url,
    /// Address of the landing account whose key op-signer holds.
    #[clap(long = "signer.address", env = "LANDER_SIGNER_ADDRESS", required = false, value_parser = nonzero_address)]
    pub signer_address: Address,
    /// PEM file with the only CA certificates trusted for op-signer's server certificate.
    #[clap(long = "signer.tls.ca", env = "LANDER_SIGNER_TLS_CA", required = false)]
    pub signer_tls_ca: PathBuf,
    /// PEM file with the client certificate that identifies the lander to op-signer. Like the
    /// other TLS files it is read again for every signature.
    #[clap(long = "signer.tls.cert", env = "LANDER_SIGNER_TLS_CERT", required = false)]
    pub signer_tls_cert: PathBuf,
    /// PEM file with the client certificate's private key.
    #[clap(long = "signer.tls.key", env = "LANDER_SIGNER_TLS_KEY", required = false)]
    pub signer_tls_key: PathBuf,
}

impl RemoteSignerArgs {
    /// The files of the mutual TLS connection.
    pub fn tls(&self) -> TlsFiles {
        TlsFiles {
            ca: self.signer_tls_ca.clone(),
            cert: self.signer_tls_cert.clone(),
            key: self.signer_tls_key.clone(),
        }
    }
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
            tls: self.raiko2_tls.as_ref().map(|files| TlsFiles {
                ca: files.raiko2_tls_ca.clone(),
                cert: files.raiko2_tls_cert.clone(),
                key: files.raiko2_tls_key.clone(),
            }),
            poll_interval: self.poll_interval(),
            request_timeout: self.rpc_timeout(),
            sgx_only: self.raiko2_sgx_only,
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

/// Parse a URL with the `https` scheme.
fn https_url(value: &str) -> Result<Url, String> {
    let url = http_url(value)?;
    if url.scheme() == "https" { Ok(url) } else { Err("the signer URL must be https".into()) }
}

/// Parse an address other than the zero address.
fn nonzero_address(value: &str) -> Result<Address, String> {
    value
        .parse::<Address>()
        .ok()
        .filter(|address| !address.is_zero())
        .ok_or_else(|| "value must be a nonzero address".into())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::flags::test_env::{ENV_LOCK, EnvGuard};
    use clap::error::ErrorKind;

    /// A value's flag, environment variable and text.
    type Setting = (&'static str, &'static str, &'static str);

    const LOCAL_SIGNER: Setting = ("--signing-key", "LANDER_SIGNING_KEY", "/key.hex");

    const REMOTE_SIGNER: [Setting; 5] = [
        ("--signer.url", "LANDER_SIGNER_URL", "https://signer:8080"),
        ("--signer.address", "LANDER_SIGNER_ADDRESS", "0x0000000000000000000000000000000000000042"),
        ("--signer.tls.ca", "LANDER_SIGNER_TLS_CA", "/tls/ca.crt"),
        ("--signer.tls.cert", "LANDER_SIGNER_TLS_CERT", "/tls/tls.crt"),
        ("--signer.tls.key", "LANDER_SIGNER_TLS_KEY", "/tls/tls.key"),
    ];

    fn parse(extra: &[&str]) -> Result<LanderArgs, clap::Error> {
        parse_settings(&[LOCAL_SIGNER], &[], extra)
    }

    fn parse_settings(
        flags: &[Setting],
        env: &[Setting],
        extra: &[&str],
    ) -> Result<LanderArgs, clap::Error> {
        let _lock = ENV_LOCK.lock().expect("env lock poisoned");
        let _env: Vec<_> = env.iter().map(|(_, name, value)| EnvGuard::set(name, value)).collect();
        let required = [
            "lander",
            "--l1.http=http://l1:8545",
            "--l2.http=http://l2:8545",
            "--comet.http=http://comet:26657",
            "--min-blocks=8",
            "--max-blocks=120",
        ];
        let flags = flags.iter().map(|(flag, _, value)| format!("{flag}={value}"));
        LanderArgs::try_parse_from(
            required.iter().chain(extra).map(|arg| arg.to_string()).chain(flags),
        )
    }

    #[test]
    fn flags_map_onto_the_runner_and_transaction_configs() {
        let secs = Duration::from_secs;
        for (extra, expected) in [
            (&[][..], (8, secs(30), secs(1), secs(300), secs(48), secs(600), secs(30))),
            (
                &[
                    "--max-batch-wait=60",
                    "--poll.interval=2000",
                    "--proof.timeout=900",
                    "--tx.resubmission-timeout=24",
                    "--tx.send-timeout=120",
                    "--rpc.timeout=5",
                ],
                (8, secs(60), secs(2), secs(900), secs(24), secs(120), secs(5)),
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
                    tx.resubmission_timeout,
                    tx.tx_send_timeout,
                    tx.network_timeout,
                ),
                expected
            );
            assert_eq!(tx.receipt_query_interval, runner.poll_interval);
            assert_eq!((args.max_blocks(), args.raiko2()), (120, None));
        }
    }

    #[test]
    fn raiko2_flags_require_its_url_and_cap_the_batch() {
        let url = "--raiko2.url=http://raiko2:8080";
        for extra in ["--raiko2.api-key=k", "--raiko2.max-blocks=100", "--raiko2.sgx-only"] {
            let error = parse(&[extra]).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::MissingRequiredArgument, "{extra}");
        }
        for (extra, max_blocks, sgx_only) in [
            (None, 64, false),
            (Some("--raiko2.max-blocks=100"), 100, false),
            (Some("--raiko2.max-blocks=200"), 120, false),
            (Some("--raiko2.sgx-only"), 64, true),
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
                    tls: None,
                    poll_interval: Duration::from_secs(1),
                    request_timeout: Duration::from_secs(5),
                    sgx_only,
                })
            );
        }
    }

    #[test]
    fn raiko2_tls_requires_all_files_and_the_url_and_is_separate_from_signer_tls() {
        let url = "--raiko2.url=https://192.0.2.1:29090";
        let [ca_env, cert_env, key_env] =
            ["LANDER_RAIKO2_TLS_CA", "LANDER_RAIKO2_TLS_CERT", "LANDER_RAIKO2_TLS_KEY"];
        let tls = [
            ("--raiko2.tls.ca", ca_env, "/raiko/server-ca.crt"),
            ("--raiko2.tls.cert", cert_env, "/raiko/client.crt"),
            ("--raiko2.tls.key", key_env, "/raiko/client.key"),
        ];
        let missing_url = parse_settings(&[LOCAL_SIGNER], &tls, &[]).unwrap_err();
        assert_eq!(missing_url.kind(), ErrorKind::MissingRequiredArgument);
        for index in 0..tls.len() {
            let mut partial = tls.to_vec();
            let (missing_flag, _, _) = partial.remove(index);
            let error = parse_settings(&REMOTE_SIGNER, &partial, &[url]).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::MissingRequiredArgument);
            assert!(error.to_string().contains(missing_flag));
        }
        for from_env in 0..=tls.len() {
            let (env, flags) = tls.split_at(from_env);
            let flags = [&REMOTE_SIGNER[..], flags].concat();
            let args = parse_settings(&flags, env, &[url]).unwrap();
            let files = args.raiko2().unwrap().tls.unwrap();
            assert_eq!(
                [files.ca, files.cert, files.key],
                tls.map(|(_, _, path)| PathBuf::from(path))
            );
            assert_eq!(args.remote_signer.unwrap().tls().key, PathBuf::from("/tls/tls.key"));
        }
    }

    #[test]
    fn a_remote_signer_comes_from_flags_the_environment_or_both() {
        for from_env in [0, 2, 5] {
            let (env, flags) = REMOTE_SIGNER.split_at(from_env);
            let args = parse_settings(flags, env, &[]).unwrap();
            let signer = args.remote_signer.unwrap();
            let tls = signer.tls();
            assert_eq!(args.signing_key, None);
            assert_eq!(signer.signer_url.as_str(), "https://signer:8080/");
            assert_eq!(signer.signer_address, Address::with_last_byte(0x42));
            assert_eq!(
                [tls.ca, tls.cert, tls.key],
                ["/tls/ca.crt", "/tls/tls.crt", "/tls/tls.key"].map(PathBuf::from)
            );
        }
    }

    #[test]
    fn both_signers_neither_or_part_of_one_are_rejected() {
        let rejected = |settings: &[Setting]| {
            let error = parse_settings(settings, &[], &[]).unwrap_err();
            let from_env = parse_settings(&[], settings, &[]).unwrap_err();
            assert_eq!(from_env.kind(), error.kind());
            error
        };
        assert_eq!(rejected(&[]).kind(), ErrorKind::MissingRequiredArgument);
        let both = [&[LOCAL_SIGNER], &REMOTE_SIGNER[..]].concat();
        assert_eq!(rejected(&both).kind(), ErrorKind::ArgumentConflict);
        let error = parse_settings(&REMOTE_SIGNER, &[LOCAL_SIGNER], &[]).unwrap_err();
        assert_eq!(error.kind(), ErrorKind::ArgumentConflict);
        for (index, setting) in REMOTE_SIGNER.into_iter().enumerate() {
            let mut partial = REMOTE_SIGNER.to_vec();
            partial.remove(index);
            let error = rejected(&partial);
            assert_eq!(error.kind(), ErrorKind::MissingRequiredArgument);
            assert!(error.to_string().contains(setting.0), "{error}");
            rejected(&[LOCAL_SIGNER, setting]);
        }
    }

    #[test]
    fn a_remote_signer_needs_https_and_a_nonzero_address() {
        for (index, value) in
            [(0, "http://signer:8080"), (1, "0x0000000000000000000000000000000000000000")]
        {
            let mut settings = REMOTE_SIGNER;
            settings[index].2 = value;
            let error = parse_settings(&settings, &[], &[]).unwrap_err();
            assert_eq!(error.kind(), ErrorKind::ValueValidation, "{value}");
        }
    }
}
