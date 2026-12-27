//! Deploy the pinned real Inbox and the root-only `EtnaSignalService` L1 runs, without planting
//! their storage.

use abci::{ChainParams, ChainParamsExt, fallback::FallbackKeys};
use alloy::{
    rpc::types::{TransactionReceipt, TransactionRequest},
    signers::local::PrivateKeySigner,
    sol,
    sol_types::{SolCall, SolConstructor, SolValue},
};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, ensure};
use test_harness::{
    ContractConsensus, StandaloneAnvil, StandaloneReth, ValidatorKey, dev_signer, mine_l1_blocks,
};

pub use lander::contracts::IEtnaInbox;

sol! {
    struct Checkpoint {
        uint48 blockNumber;
        bytes32 blockHash;
        bytes32 stateRoot;
    }

    interface EtnaInbox {
        function init(address _owner) external;
        function saveCheckpoint(Checkpoint calldata _checkpoint) external;
    }

    contract EtnaSignalService {
        constructor(address _syncer, address _remote, address _pauser, bool _usesBeaconRoots);
        function init(address _owner) external;
        function upgradeTo(address newImplementation) external;
    }

    contract ERC1967Proxy {
        constructor(address _logic, bytes memory _data);
    }

    interface MockLandProofVerifier {
        function setExpectedStatementHash(bytes32 _statementHash) external;
    }

    interface MockUnzenInbox {
        function setCoreState(
            uint48 _nextProposalId,
            uint48 _lastFinalizedProposalId,
            bytes32 _lastFinalizedBlockHash
        ) external;
        function setProposeCutoff(uint48 _cutoff) external;
    }
}

pub const L2_CHAIN_ID: u64 = 167001;
/// Seconds.
pub const MAX_ANCHOR_AGE: u64 = 7_200;
/// Anvil's fifth development account: the only account that may send `setEtnaGenesis`.
pub const GENESIS_SETTER: Address =
    alloy_primitives::address!("15d34AAf54267DB7D7c367839AAf71A00a2C6A65");
/// A deployed protocol instance on one disposable Osaka anvil.
pub struct ContractFixture {
    pub anvil: StandaloneAnvil,
    pub l2: StandaloneReth,
    pub inbox: Address,
    pub verifier: Address,
    pub admin: Address,
    pub params: ChainParams,
    pub parent_header: Header,
    pub fallback_keys: FallbackKeys,
    pub keys: Vec<ValidatorKey>,
    pub key_storage: tempfile::TempDir,
}

impl ContractFixture {
    pub async fn deploy() -> Result<Self> {
        Self::deploy_config(1, 120).await
    }

    /// `count` fallback keys and the unsettled limit U.
    pub async fn deploy_config(count: usize, unsettled_limit: u64) -> Result<Self> {
        Self::deploy_network(count, unsettled_limit, None).await
    }

    /// A switching network whose start stays unwritten until [`GENESIS_SETTER`] sends
    /// `setEtnaGenesis`.
    pub async fn deploy_switching(fork_after: u64) -> Result<Self> {
        Self::deploy_network(1, 120, Some(fork_after)).await
    }

    async fn deploy_network(
        count: usize,
        unsettled_limit: u64,
        switching: Option<u64>,
    ) -> Result<Self> {
        let anvil = StandaloneAnvil::start().await?;
        let p = &anvil.provider;
        let owner = dev_signer().address();
        let admin = "0x70997970C51812dc3A010C7d01b50e0d17dc79C8".parse()?;
        let l1_chain_id: U256 = p.raw_request("eth_chainId".into(), ()).await?;
        let key_storage = tempfile::Builder::new().prefix("etna-keys-").tempdir_in("/tmp")?;
        let mut keys = Vec::new();
        for i in 0..count {
            keys.push(test_harness::create_validator_key(&key_storage.path().join(i.to_string()))?);
        }
        let switch = match switching {
            Some(fork_after) => {
                let unzen_inbox = deploy(p, owner, "MockUnzenInbox", vec![]).await?;
                let head = p.get_block_by_number(alloy_eips::BlockNumberOrTag::Latest).await?;
                Some(abci::SwitchConfig {
                    unzen_inbox,
                    fork_timestamp: head.context("L1 head")?.header.timestamp + fork_after,
                    // L1-side scenarios read no L2 SignalService or staking implementation.
                    signal_service_implementation: Address::repeat_byte(0x5e),
                    staking_implementation: Address::repeat_byte(0x5f),
                })
            }
            None => None,
        };
        let builtin = ChainParams::builtin(L2_CHAIN_ID)?;
        let mut generation_keys: Vec<_> = keys.iter().map(|key| key.pubkey()).collect();
        generation_keys.sort();
        let fallback_keys = FallbackKeys::new(generation_keys)?;
        let l2 = StandaloneReth::start().await?;
        let parent_header = l2
            .provider
            .get_block_by_number(alloy_eips::BlockNumberOrTag::Number(0))
            .await?
            .context("EL genesis")?
            .header
            .inner;
        let genesis_hash = parent_header.hash_slow();
        let verifier = deploy(p, owner, "MockLandProofVerifier", vec![]).await?;
        // The SignalService and the Inbox name each other: the SignalService first authorizes the
        // owner, and its upgrade below authorizes the Inbox proxy.
        let signal = proxy(
            p,
            owner,
            deploy_signal_service(p, owner, owner).await?,
            EtnaSignalService::initCall { _owner: owner }.abi_encode().into(),
        )
        .await?;
        let inbox_impl = deploy(
            p,
            owner,
            "EtnaInbox",
            // The one constructor argument, a static struct.
            IEtnaInbox::Config {
                unzenInbox: switch.as_ref().map_or(Address::ZERO, |switch| switch.unzen_inbox),
                etnaForkTime: switch
                    .as_ref()
                    .map_or(0, |switch| switch.fork_timestamp)
                    .try_into()?,
                // Set exactly on a switching network, as the constructor requires.
                genesisSetter: if switch.is_some() { GENESIS_SETTER } else { Address::ZERO },
                proofVerifier: verifier,
                signalService: signal,
                etnaStaking: builtin.staking,
                l2ChainId: L2_CHAIN_ID,
                maxBatchBlocks: 1000,
                unsettledLimit: unsettled_limit,
                maxAnchorAge: U256::from(MAX_ANCHOR_AGE),
            }
            .abi_encode(),
        )
        .await?;
        let inbox =
            proxy(p, owner, inbox_impl, EtnaInbox::initCall { _owner: owner }.abi_encode().into())
                .await?;
        let signal_impl = deploy_signal_service(p, owner, inbox).await?;
        transact(
            p,
            owner,
            signal,
            EtnaSignalService::upgradeToCall { newImplementation: signal_impl }.abi_encode(),
        )
        .await?;
        let params = ChainParams {
            inbox,
            l1_chain_id,
            unsettled_limit,
            fee_recipient: Address::repeat_byte(0x77),
            switch: switch.clone(),
            ..builtin
        };
        let (start_hash, start_root) = if switch.is_some() {
            (B256::ZERO, B256::ZERO)
        } else {
            (genesis_hash, parent_header.state_root)
        };
        let input = IEtnaInbox::InitParams {
            genesisBlockHash: start_hash,
            genesisStateRoot: start_root,
            fallbackKeys: contract_keys(&fallback_keys),
            // No candidate is ever usable: the fallback keys sign every block.
            minTotalStake: U256::MAX,
        };
        transact(p, owner, inbox, IEtnaInbox::activateCall { _params: input }.abi_encode()).await?;
        mine_l1_blocks(p, 3).await?;
        ensure!(Self::checkpoint_at(p, inbox).await? == (0, start_hash), "real proxy checkpoint");
        Ok(Self {
            anvil,
            l2,
            inbox,
            verifier,
            admin,
            params,
            parent_header,
            fallback_keys,
            keys,
            key_storage,
        })
    }

    pub async fn checkpoint(&self) -> Result<(u64, B256)> {
        Self::checkpoint_at(&self.anvil.provider, self.inbox).await
    }

    async fn checkpoint_at(provider: &RootProvider, inbox: Address) -> Result<(u64, B256)> {
        let value = view(provider, inbox, IEtnaInbox::lastCheckpointCall {}).await?;
        Ok((value.height.to(), value.blockHash))
    }

    /// Starts one consensus node per deployed key, each signing with that key.
    pub async fn start_consensus(&self) -> Result<ContractConsensus> {
        let dirs = (0..self.keys.len()).map(|i| self.key_storage.path().join(i.to_string()));
        let l1_http = self.anvil.http.clone();
        ContractConsensus::start(l1_http, &self.l2, self.params.clone(), dirs.collect()).await
    }

    pub async fn set_min_total_stake(&self, value: U256) -> Result<()> {
        let call = IEtnaInbox::setMinTotalStakeCall { _value: value }.abi_encode();
        transact(&self.anvil.provider, dev_signer().address(), self.inbox, call).await.map(drop)
    }

    pub async fn set_fallback_keys(&self, keys: &FallbackKeys) -> Result<()> {
        let call = IEtnaInbox::setFallbackKeysCall { _keys: contract_keys(keys) }.abi_encode();
        transact(&self.anvil.provider, dev_signer().address(), self.inbox, call).await.map(drop)
    }

    pub async fn expect_statement(&self, hash: B256) -> Result<()> {
        transact(
            &self.anvil.provider,
            self.admin,
            self.verifier,
            MockLandProofVerifier::setExpectedStatementHashCall { _statementHash: hash }
                .abi_encode(),
        )
        .await
        .map(drop)
    }
}

fn contract_keys(keys: &FallbackKeys) -> Vec<IEtnaInbox::FallbackKey> {
    keys.keys()
        .iter()
        .map(|key| IEtnaInbox::FallbackKey { ckPrefix: key.prefix(), ckX: key.x() })
        .collect()
}

/// Submit one call from an unlocked anvil account.
pub async fn transact(
    provider: &RootProvider,
    sender: Address,
    to: Address,
    input: Vec<u8>,
) -> Result<TransactionReceipt> {
    let selector = alloy_primitives::hex::encode(input.get(..4).unwrap_or(&input));
    let mut request = TransactionRequest::default().from(sender).to(to).input(input.into());
    let estimate = provider
        .estimate_gas(request.clone())
        .await
        .with_context(|| format!("fixture call {to} selector {selector} estimate"))?;
    request.gas = Some(estimate.saturating_add(estimate / 5));
    let receipt = provider.send_transaction(request).await?.get_receipt().await?;
    ensure!(
        receipt.status(),
        "fixture call {to} selector {selector} reverted: {:?}",
        receipt.transaction_hash
    );
    Ok(receipt)
}

/// L1 runs the root-only SignalService, which never reads L1's own beacon roots.
async fn deploy_signal_service(
    provider: &RootProvider,
    from: Address,
    syncer: Address,
) -> Result<Address> {
    deploy(
        provider,
        from,
        "EtnaSignalService",
        EtnaSignalService::constructorCall {
            _syncer: syncer,
            _remote: Address::repeat_byte(0xdd),
            _pauser: from,
            _usesBeaconRoots: false,
        }
        .abi_encode(),
    )
    .await
}

async fn proxy(
    provider: &RootProvider,
    sender: Address,
    implementation: Address,
    data: Bytes,
) -> Result<Address> {
    deploy(
        provider,
        sender,
        "ERC1967Proxy",
        ERC1967Proxy::constructorCall { _logic: implementation, _data: data }.abi_encode(),
    )
    .await
}

async fn deploy(
    provider: &RootProvider,
    sender: Address,
    contract: &str,
    constructor: Vec<u8>,
) -> Result<Address> {
    let artifacts: serde_json::Value = serde_json::from_str(include_str!("../bytecode.json"))?;
    let mut code = artifacts[contract]
        .as_str()
        .context("artifact creation bytecode")?
        .parse::<Bytes>()?
        .to_vec();
    code.extend(constructor);
    let mut request = TransactionRequest::default().from(sender).input(code.into());
    let estimate = provider.estimate_gas(request.clone()).await?;
    request.gas = Some(estimate.saturating_add(estimate / 5));
    let receipt = provider.send_transaction(request).await?.get_receipt().await?;
    ensure!(receipt.status(), "fixture contract deployment reverted");
    receipt.contract_address.context("deployment receipt lacks contract address")
}

pub async fn view<C: SolCall>(provider: &RootProvider, to: Address, call: C) -> Result<C::Return> {
    let request = TransactionRequest::default().to(to).input(call.abi_encode().into());
    Ok(C::abi_decode_returns(&provider.call(request).await?)?)
}

pub async fn receipt(provider: &RootProvider, hash: B256) -> Result<TransactionReceipt> {
    test_harness::wait_until(
        "actual-contract transaction receipt",
        std::time::Duration::from_secs(20),
        std::time::Duration::from_millis(25),
        || async { Ok(provider.get_transaction_receipt(hash).await?) },
    )
    .await
}

pub async fn land_as(
    provider: &RootProvider,
    signer: PrivateKeySigner,
    batch: &lander::PreparedBatch,
) -> Result<TransactionReceipt> {
    use lander::tx::LandingSender;
    let config = lander::tx::TxManagerConfig {
        receipt_query_interval: std::time::Duration::from_millis(50),
        ..Default::default()
    };
    let chain_id = provider.get_chain_id().await?;
    let sender =
        lander::tx::TxSender::new(provider.clone(), signer.into(), config, chain_id).await?;
    let balance = provider.get_balance(sender.sender()).await?;
    let landed = sender.land(batch, &Bytes::from_static(&[0])).await?;
    let paid = balance - provider.get_balance(sender.sender()).await?;
    ensure!(paid == U256::from(landed.fee), "paid {paid} wei, reported {}", landed.fee);
    receipt(provider, landed.transaction_hash).await
}

pub async fn land(
    provider: &RootProvider,
    batch: &lander::PreparedBatch,
) -> Result<TransactionReceipt> {
    land_as(provider, dev_signer(), batch).await
}
