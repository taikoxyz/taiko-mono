//! The devnet boot sequence (see [`Devnet::start`](crate::Devnet::start)).

use std::{
    fs,
    path::{Path, PathBuf},
    time::Duration,
};

use abci::{
    ChainParams, ChainParamsExt, GenesisRecord, RpcL1Source, build_genesis, fallback::FallbackKeys,
};
use alloy_eips::BlockNumberOrTag;
use alloy_primitives::{B256, U256};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, ensure};
use rpc::client::{
    DEFAULT_HTTP_TIMEOUT, build_jwt_http_provider, connect_http_with_timeout, read_jwt_secret,
};
use url::Url;

use crate::{
    DevnetSpec,
    app::{AppConfig, AppNode, free_port},
    comet_node::{CometNode, start_validators},
    cometbft::CmtClient,
    docker::{DockerEnv, host_port},
    keys::{ValidatorKey, validator_keys},
    l1::finalized_number,
    lander::{Lander, LanderCtx},
    planter::{InboxValues, Planter},
    wait::wait_until,
};

/// Default anvil image (override with `ANVIL_IMAGE`), pinned like `tests/entrypoint.sh`'s.
const ANVIL_IMAGE: &str = "ghcr.io/foundry-rs/foundry:v1.5.1";
/// Published image of the pinned EL revision (override: `ALETHIA_RETH_IMAGE`).
pub(crate) const RETH_IMAGE: &str = "us-docker.pkg.dev/evmchain/images/alethia-reth@sha256:03cdd503d1b4434b8e9910d4ea91506c0dde22059a315883ad4bdd99c472f390";

/// anvil's command line after the image: 1 s blocks, `finalized = latest − 2`.
const ANVIL_CMD: &str = "--host 0.0.0.0 --block-time 1 --slots-in-an-epoch 1 --gas-limit 200000000";
/// alethia-reth's command line after the image. The proof window is reth's maximum because
/// tests read `eth_getProof` at past L2 blocks. The devnet settles its blocks sooner than reth's
/// default threshold of 50 persists them.
pub(crate) const RETH_CMD: &str = "./alethia-reth node --chain /genesis.json --devnet-etna-timestamp 0 --http \
    --http.addr 0.0.0.0 --http.api eth,net,debug,admin --rpc.eth-proof-window 1209600 \
    --authrpc.addr 0.0.0.0 --authrpc.jwtsecret /jwt.hex --disable-discovery \
    --engine.persistence-threshold 2";

/// Deadline for a container's RPC to come up.
pub(crate) const RPC_TIMEOUT: Duration = Duration::from_secs(90);
/// Poll interval of the readiness waits.
pub(crate) const POLL: Duration = Duration::from_millis(250);

/// One alethia-reth container.
#[derive(Clone, Debug)]
pub(crate) struct RethNode {
    /// Public JSON-RPC URL on the host.
    pub http: Url,
    /// Engine API URL on the host.
    pub auth: Url,
}

/// Everything [`boot`] starts.
pub(crate) struct Booted {
    /// The fake lander.
    pub lander: Lander,
    /// The apps, by validator index.
    pub apps: Vec<AppNode>,
    pub comets: Vec<CometNode>,
    /// The CometBFT RPC clients, by validator index.
    pub cmt: Vec<CmtClient>,
    /// The alethia-reth nodes, by validator index.
    pub reth: Vec<RethNode>,
    /// anvil provider.
    pub l1: RootProvider,
    /// The validator keys.
    pub keys: Vec<ValidatorKey>,
    /// The chain parameters the apps run with.
    pub params: ChainParams,
    /// The planted genesis record.
    pub genesis: GenesisRecord,
    /// Writes L1 state.
    pub planter: Planter,
}

/// Boots the devnet `id` into `docker`, keeping files under `tmp`.
pub(crate) async fn boot(
    id: &str,
    spec: &DevnetSpec,
    docker: &mut DockerEnv,
    tmp: &Path,
) -> Result<Booted> {
    let n = spec.validators;
    let jwt = jwt_path()?;

    // 1. L1 and ELs.
    let anvil = format!("abci-{id}-anvil");
    let anvil_image = image("ANVIL_IMAGE", ANVIL_IMAGE);
    let mut args = vec!["-p", "127.0.0.1::8545", "--entrypoint", "anvil", &anvil_image];
    args.extend(ANVIL_CMD.split_whitespace());
    docker.run(&anvil, &args).await?;
    let l1_http = local_url(host_port(&anvil, 8545).await?)?;
    let l1 = connect_http_with_timeout(l1_http.clone(), DEFAULT_HTTP_TIMEOUT);
    wait_until("anvil RPC", RPC_TIMEOUT, POLL, || async { Ok(Some(l1.get_block_number().await?)) })
        .await?;
    let expected = crate::EtnaGenesis::build()?;
    let genesis_path = tmp.join("genesis.json");
    fs::write(&genesis_path, &expected.json)?;
    let genesis_mount = format!("{}:/genesis.json:ro", genesis_path.display());
    let reth_image = image("ALETHIA_RETH_IMAGE", RETH_IMAGE);
    let jwt_mount = format!("{}:/jwt.hex:ro", jwt.display());
    let reth_names: Vec<String> = (0..n).map(|i| format!("abci-{id}-reth-{i}")).collect();
    for name in &reth_names {
        // Fixed host ports survive a container restart. Both are bound before either is released,
        // so they differ.
        let (http, auth) = {
            let free = || std::net::TcpListener::bind("127.0.0.1:0");
            let (http, auth) = (free()?, free()?);
            (format!("{}:8545", http.local_addr()?), format!("{}:8551", auth.local_addr()?))
        };
        let mut args =
            vec!["-p", &http, "-p", &auth, "-v", &jwt_mount, "-v", &genesis_mount, &reth_image];
        args.extend(RETH_CMD.split_whitespace());
        docker.run(name, &args).await?;
    }

    let mut reth = Vec::with_capacity(n);
    for name in &reth_names {
        let node = RethNode {
            http: local_url(host_port(name, 8545).await?)?,
            auth: local_url(host_port(name, 8551).await?)?,
        };
        let provider = connect_http_with_timeout(node.http.clone(), DEFAULT_HTTP_TIMEOUT);
        wait_until(&format!("{name} RPC"), RPC_TIMEOUT, POLL, || async {
            Ok(Some(provider.get_chain_id().await?))
        })
        .await?;
        expected.verify(&provider).await?;
        reth.push(node);
    }

    // 2. The L2 genesis anchor and the chain parameters.
    let l2 = connect_http_with_timeout(reth[0].http.clone(), DEFAULT_HTTP_TIMEOUT);
    let chain_id = l2.get_chain_id().await?;
    let genesis_hash = genesis_block(&l2).await?;
    for node in &reth[1..] {
        let other =
            genesis_block(&connect_http_with_timeout(node.http.clone(), DEFAULT_HTTP_TIMEOUT))
                .await?;
        ensure!(other == genesis_hash, "alethia-reth genesis hashes differ");
    }
    let params = ChainParams {
        unsettled_limit: spec.unsettled_limit,
        l1_chain_id: l1.raw_request("eth_chainId".into(), ()).await?,
        ..ChainParams::builtin(chain_id)?
    };
    params.validate()?;
    for node in &reth {
        let l2 = connect_http_with_timeout(node.http.clone(), DEFAULT_HTTP_TIMEOUT);
        expected.verify_staking(&l2, &auth_provider(node.auth.clone())?, params.staking).await?;
    }

    // 3. L1 state: the initialized Inbox in block L1_0.
    let keys = validator_keys(n);
    let planter = Planter::new(l1.clone(), params.inbox);
    planter.install().await?;
    let mut generation_keys: Vec<_> =
        keys[..spec.fallback_keys].iter().map(|k| k.pubkey()).collect();
    generation_keys.sort();
    let fallback_keys = FallbackKeys::new(generation_keys)?;
    let genesis = plant_genesis(&planter, &params, spec, &fallback_keys, genesis_hash).await?;
    let l1_0 = genesis.l1_0;
    tracing::info!(l1_0, %genesis_hash, fallback_keys = %fallback_keys.hash(), "genesis planted");

    // 4. Genesis, once L1_0 is final.
    wait_until("L1 finalized >= L1_0", RPC_TIMEOUT, POLL, || async {
        Ok((finalized_number(&l1).await? >= l1_0).then_some(()))
    })
    .await?;
    let genesis_doc = build_genesis(&RpcL1Source::new(l1.clone()), &params).await?;

    // 5. The apps, listening before CometBFT starts.
    let mut apps = Vec::with_capacity(n);
    for (i, node) in reth.iter().enumerate() {
        let config = AppConfig {
            index: i,
            reth: node.clone(),
            l1_http: l1_http.clone(),
            params: ChainParams { fee_recipient: keys[i].pubkey().address(), ..params.clone() },
            jwt: jwt.clone(),
            store_dir: tmp.join(format!("app-{i}")),
            port: free_port()?,
        };
        apps.push(AppNode::start(config).await?);
    }

    // 6. CometBFT.
    let mut key_dirs = Vec::with_capacity(n);
    for (i, key) in keys.iter().enumerate() {
        let dir = tmp.join(format!("key-{i}"));
        fs::create_dir_all(dir.join("states"))?;
        fs::write(dir.join("key.json"), key.priv_validator_key_json().to_string())?;
        key_dirs.push(dir);
    }
    let (comets, cmt) =
        start_validators(tmp, &apps, &key_dirs, &genesis_doc.chain_id, spec.timeout_commit_ms)?;
    for (i, client) in cmt.iter().enumerate() {
        wait_until(&format!("CometBFT {i} RPC"), RPC_TIMEOUT, POLL, || async {
            Ok(Some(client.latest_height().await?))
        })
        .await?;
    }

    // 7. The fake lander.
    let lander = Lander::spawn(LanderCtx { planter: planter.clone(), l2, cmt: cmt[0].clone() });

    Ok(Booted { lander, apps, comets, cmt, reth, l1, keys, params, genesis, planter })
}

/// The hash of block 0 of the EL behind `l2`.
async fn genesis_block(l2: &RootProvider) -> Result<B256> {
    let block = l2
        .get_block_by_number(BlockNumberOrTag::Number(0))
        .await?
        .context("alethia-reth has no block 0")?;
    Ok(block.header.hash)
}

/// Plants the initialized Inbox into an L1 block `L1_0`; returns the genesis record. The minimum
/// total stake is `U256::MAX` so no candidate is usable and the fallback keys sign.
async fn plant_genesis(
    planter: &Planter,
    params: &ChainParams,
    spec: &DevnetSpec,
    fallback_keys: &FallbackKeys,
    genesis_hash: B256,
) -> Result<GenesisRecord> {
    let mut next = planter.next_block().await?;
    let l1_0 = next.number();
    let genesis =
        GenesisRecord { config_hash: params.config_hash(), genesis_height: 0, l1_0, genesis_hash };
    next.plant_inbox(&InboxValues {
        recovery_generation: Some(0),
        last_checkpoint: Some((0, genesis_hash)),
        genesis: Some(genesis.clone()),
        max_anchor_age: Some(spec.max_anchor_age),
        fallback_keys: Some(fallback_keys.clone()),
        min_total_stake: Some(U256::MAX),
        ..Default::default()
    })
    .await?;
    let mined = next.commit().await?;
    ensure!(mined == l1_0, "genesis landed in L1 block {mined}, expected {l1_0}");
    Ok(genesis)
}

/// `http://127.0.0.1:<port>/`.
pub(crate) fn local_url(port: u16) -> Result<Url> {
    Ok(Url::parse(&format!("http://127.0.0.1:{port}/"))?)
}

/// The image named by env var `var`, or `default`.
fn image(var: &str, default: &str) -> String {
    std::env::var(var).unwrap_or_else(|_| default.to_string())
}

/// The package's test JWT secret (`tests/docker/jwt.hex`).
pub(crate) fn jwt_path() -> Result<PathBuf> {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../tests/docker/jwt.hex");
    path.canonicalize().with_context(|| format!("JWT secret {}", path.display()))
}

/// A provider for the JWT-authenticated Engine endpoint `auth`, signing with the test secret.
pub(crate) fn auth_provider(auth: Url) -> Result<RootProvider> {
    let secret = read_jwt_secret(&jwt_path()?).context("unreadable test JWT secret")?;
    Ok(build_jwt_http_provider(auth, secret, DEFAULT_HTTP_TIMEOUT))
}
