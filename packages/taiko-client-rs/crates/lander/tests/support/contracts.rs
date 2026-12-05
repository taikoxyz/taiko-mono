//! Deploy the pinned real Inbox and the root-only `EtnaSignalService` L1 runs, without planting
//! their storage.

use abci::{ChainParams, ChainParamsExt, GenerationTiming, GenesisRecord, fallback::FallbackKeys};
use alloy::{
    rpc::types::{TransactionReceipt, TransactionRequest},
    signers::{SignerSync, local::PrivateKeySigner},
    sol,
    sol_types::{SolCall, SolConstructor},
};
use alloy_consensus::{Header, SignableTransaction, TxEnvelope};
use alloy_eips::{BlockId, eip2718::Encodable2718};
use alloy_primitives::{Address, B256, Bytes, U256};
use alloy_provider::{Provider, RootProvider};
use anyhow::{Context, Result, ensure};
use std::process::Command;
use test_harness::{StandaloneAnvil, StandaloneReth, ValidatorKey, dev_signer, mine_l1_blocks};

sol!(EtnaInboxBootstrap, "../../crates/lander/tests/fixtures/contracts/EtnaInboxBootstrap.json");
sol!(EtnaInbox, "../../crates/lander/tests/fixtures/contracts/EtnaInbox.json");
/// Kept apart from EtnaInbox: both ABIs declare `ICheckpointStore`.
mod signal_service {
    alloy::sol!(
        EtnaSignalService,
        "../../crates/lander/tests/fixtures/contracts/EtnaSignalService.json"
    );
}
pub use signal_service::EtnaSignalService;
sol!(ERC1967Proxy, "../../crates/lander/tests/fixtures/contracts/ERC1967Proxy.json");
sol!(
    MockLandProofVerifier,
    "../../crates/lander/tests/fixtures/contracts/MockLandProofVerifier.json"
);
sol!(MockUnzenInbox, "../../crates/lander/tests/fixtures/contracts/MockUnzenInbox.json");

pub const L2_CHAIN_ID: u64 = 167001;
/// Seconds.
pub const FORCED_INCLUSION_DELAY: u64 = 3_600;
/// Seconds.
pub const MAX_ANCHOR_AGE: u64 = 7_200;
/// Anvil's third development key: neither the lander nor the admin.
pub const USER_KEY: &str = "5de4111afa1a4b94908f83103eb1f1706367c2e68ca870fc3fb9a804cdab365a";
/// Anvil's fifth development account: the only account that may send `setOrigin`.
pub const ORIGIN_MULTISIG: Address =
    alloy_primitives::address!("15d34AAf54267DB7D7c367839AAf71A00a2C6A65");
/// A deployed protocol instance on one disposable Osaka anvil.
pub struct ContractFixture {
    pub anvil: StandaloneAnvil,
    pub l2: StandaloneReth,
    pub inbox: Address,
    pub signal: Address,
    pub verifier: Address,
    pub admin: Address,
    pub params: ChainParams,
    pub genesis: GenesisRecord,
    /// What `init` writes to slot 282.
    pub timing: GenerationTiming,
    pub parent_header: Header,
    /// The signer-generated keys; they sign every block while `minTotalStake` stays at its
    /// maximum.
    pub fallback_keys: FallbackKeys,
    pub keys: Vec<ValidatorKey>,
    pub signer_storage: tempfile::TempDir,
    /// The mock live Unzen Inbox of a switching deployment; `None` on a new network.
    pub unzen: Option<Address>,
}

/// A switching deployment's Unzen side.
#[derive(Clone, Copy, Debug)]
pub struct Switching {
    /// The only caller the checkpoint forwarder accepts.
    pub unzen: Address,
    /// `ETNA_FORK_TIME` in L1 Unix seconds.
    pub fork_time: u64,
    pub origin_multisig: Address,
}

impl ContractFixture {
    pub async fn deploy() -> Result<Self> {
        Self::deploy_validators(1).await
    }

    /// Creates the fallback keys with the shipped signer CLI.
    pub async fn deploy_validators(count: usize) -> Result<Self> {
        Self::deploy_config(count, 120).await
    }

    /// `count` fallback keys and the unsettled limit U.
    pub async fn deploy_config(count: usize, unsettled_limit: u64) -> Result<Self> {
        Self::deploy_network(count, unsettled_limit, None).await
    }

    /// A switching network whose start stays unwritten until [`ORIGIN_MULTISIG`] sends
    /// `setOrigin`; `genesis` is that unwritten start (height 0, zero hash and root).
    pub async fn deploy_switching(fork_after: u64) -> Result<(Self, Switching)> {
        Self::deploy_network(1, 120, Some(fork_after)).await.map(|fixture| {
            let switch = fixture.params.switch.as_ref().expect("switching parameters");
            let switching = Switching {
                unzen: switch.unzen_inbox,
                fork_time: switch.fork_timestamp,
                origin_multisig: ORIGIN_MULTISIG,
            };
            (fixture, switching)
        })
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
        let bootstrap =
            deploy(p, owner, include_str!("../fixtures/contracts/EtnaInboxBootstrap.json"), vec![])
                .await?;
        let inbox = proxy(
            p,
            owner,
            bootstrap,
            EtnaInboxBootstrap::initCall { _owner: owner }.abi_encode().into(),
        )
        .await?;
        let l1_chain_id: U256 = p.raw_request("eth_chainId".into(), ()).await?;
        let signer_storage = tempfile::Builder::new().prefix("etna-signer-").tempdir_in("/tmp")?;
        let binary = test_harness::signer_binary()?;
        let mut keys = Vec::new();
        for i in 0..count {
            // Consensus start runs `init-state` once the genesis chain ID is known.
            let dir = signer_storage.path().join(i.to_string());
            std::fs::create_dir(&dir)?;
            let key_file = dir.join("key.json");
            let generated =
                Command::new(&binary).arg("keygen").arg("--priv-key").arg(&key_file).output()?;
            ensure!(
                generated.status.success(),
                "explicit keygen failed: {}",
                String::from_utf8_lossy(&generated.stderr)
            );
            test_harness::init_signer_domains_log(&dir)?;
            keys.push(ValidatorKey::from_file(&key_file)?);
        }
        let unzen = match switching {
            Some(_) => Some(
                deploy(p, owner, include_str!("../fixtures/contracts/MockUnzenInbox.json"), vec![])
                    .await?,
            ),
            None => None,
        };
        let now = p
            .get_block_by_number(alloy_eips::BlockNumberOrTag::Latest)
            .await?
            .context("L1 head")?
            .header
            .timestamp;
        let switch = match (unzen, switching) {
            (Some(unzen_inbox), Some(fork_after)) => Some(abci::SwitchConfig {
                unzen_inbox,
                fork_timestamp: now + fork_after,
                // L1-side scenarios read no L2 SignalService or staking implementation.
                signal_service_implementation: Address::repeat_byte(0x5e),
                staking_implementation: Address::repeat_byte(0x5f),
            }),
            _ => None,
        };
        let params = ChainParams {
            inbox,
            l1_chain_id,
            unsettled_limit,
            fee_recipient: Address::repeat_byte(0x77),
            switch: switch.clone(),
            ..ChainParams::builtin(L2_CHAIN_ID)?
        };
        let mut origin_keys: Vec<_> = keys.iter().map(|key| key.pubkey()).collect();
        origin_keys.sort();
        let fallback_keys = FallbackKeys::new(origin_keys)?;
        let l2 = StandaloneReth::start().await?;
        let parent_header = l2
            .provider
            .get_block_by_number(alloy_eips::BlockNumberOrTag::Number(0))
            .await?
            .context("EL genesis")?
            .header
            .inner;
        let genesis_hash = parent_header.hash_slow();
        let verifier = deploy(
            p,
            owner,
            include_str!("../fixtures/contracts/MockLandProofVerifier.json"),
            vec![],
        )
        .await?;
        // L1 runs the root-only SignalService, which never reads L1's own beacon roots.
        let signal_impl = deploy(
            p,
            owner,
            include_str!("../fixtures/contracts/EtnaSignalService.json"),
            EtnaSignalService::constructorCall {
                _syncer: inbox,
                _remote: Address::repeat_byte(0xdd),
                _pauser: owner,
                _usesBeaconRoots: false,
            }
            .abi_encode(),
        )
        .await?;
        let signal = proxy(
            p,
            owner,
            signal_impl,
            EtnaSignalService::initCall { _owner: owner }.abi_encode().into(),
        )
        .await?;
        let inbox_impl = deploy(
            p,
            owner,
            include_str!("../fixtures/contracts/EtnaInbox.json"),
            EtnaInbox::constructorCall {
                _config: IEtnaInbox::Config {
                    unzenInbox: unzen.unwrap_or_default(),
                    etnaForkTime: switch
                        .as_ref()
                        .map_or(0, |switch| switch.fork_timestamp)
                        .try_into()?,
                    // Set exactly on a switching network, as the constructor requires.
                    originMultisig: if switch.is_some() { ORIGIN_MULTISIG } else { Address::ZERO },
                    proofVerifier: verifier,
                    signalService: signal,
                    etnaStaking: params.staking,
                    l2ChainId: L2_CHAIN_ID,
                    maxBatchBlocks: 1000,
                    forcedInclusionFeeInGwei: 1,
                    forcedInclusionFeeDoubleThreshold: 50,
                    protocolFeeRecipient: admin,
                    unsettledLimit: params.unsettled_limit,
                },
            }
            .abi_encode(),
        )
        .await?;
        let (start_hash, start_root) = if switch.is_some() {
            (B256::ZERO, B256::ZERO)
        } else {
            (genesis_hash, parent_header.state_root)
        };
        let input = IEtnaInbox::InitParams {
            genesisBlockHash: start_hash,
            genesisStateRoot: start_root,
            fallbackKeys: fallback_keys
                .keys()
                .iter()
                .map(|key| IEtnaInbox::FallbackKey { ckPrefix: key.prefix(), ckX: key.x() })
                .collect(),
            // No candidate is ever usable: the fallback keys sign every block.
            minTotalStake: U256::MAX,
            forcedInclusionDelay: U256::from(FORCED_INCLUSION_DELAY),
            maxAnchorAge: U256::from(MAX_ANCHOR_AGE),
        };
        let initialized = transact(
            p,
            owner,
            inbox,
            EtnaInbox::upgradeToAndCallCall {
                _newImplementation: inbox_impl,
                _data: EtnaInbox::initCall { _params: input }.abi_encode().into(),
            }
            .abi_encode(),
        )
        .await?;
        let genesis = GenesisRecord {
            config_hash: params.config_hash(),
            genesis_height: 0,
            l1_0: initialized.block_number.context("owner init block")?,
            genesis_hash: start_hash,
            genesis_state_root: start_root,
        };
        let timing = GenerationTiming {
            forced_inclusion_delay: FORCED_INCLUSION_DELAY,
            max_anchor_age: MAX_ANCHOR_AGE,
        };
        mine_l1_blocks(p, 3).await?;
        ensure!(Self::checkpoint_at(p, inbox).await? == (0, start_hash), "real proxy checkpoint");
        Ok(Self {
            anvil,
            l2,
            inbox,
            signal,
            verifier,
            admin,
            params,
            genesis,
            timing,
            parent_header,
            fallback_keys,
            keys,
            signer_storage,
            unzen,
        })
    }

    pub async fn checkpoint(&self) -> Result<(u64, B256)> {
        Self::checkpoint_at(&self.anvil.provider, self.inbox).await
    }

    async fn checkpoint_at(provider: &RootProvider, inbox: Address) -> Result<(u64, B256)> {
        let value = view(provider, inbox, EtnaInbox::lastCheckpointCall {}, None).await?;
        Ok((value.height.to(), value.blockHash))
    }

    pub async fn set_rejects(&self, rejects: bool) -> Result<()> {
        transact(
            &self.anvil.provider,
            self.admin,
            self.verifier,
            MockLandProofVerifier::setRejectsCall { _rejects: rejects }.abi_encode(),
        )
        .await
        .map(drop)
    }

    pub async fn forced_inclusion_state(&self) -> Result<(u64, u64)> {
        let state =
            view(&self.anvil.provider, self.inbox, EtnaInbox::getForcedInclusionStateCall {}, None)
                .await?;
        Ok((state.head_.to(), state.tail_.to()))
    }

    /// Pays exactly the current fee from [`USER_KEY`]; returns the receipt, bytes and fee in wei.
    pub async fn save_forced_inclusion(
        &self,
        payload: &[u8],
    ) -> Result<(TransactionReceipt, Bytes, U256)> {
        let p = &self.anvil.provider;
        let fee_gwei =
            view(p, self.inbox, EtnaInbox::getCurrentForcedInclusionFeeCall {}, None).await?;
        let fee = U256::from(fee_gwei) * U256::from(1_000_000_000u64);
        let signer: PrivateKeySigner = USER_KEY.parse()?;
        let tx = alloy_consensus::TxEip1559 {
            chain_id: p.get_chain_id().await?,
            nonce: p.get_transaction_count(signer.address()).await?,
            gas_limit: 1_000_000,
            max_fee_per_gas: 20_000_000_000,
            max_priority_fee_per_gas: 1_000_000_000,
            to: alloy_primitives::TxKind::Call(self.inbox),
            value: fee,
            input: EtnaInbox::saveForcedInclusionCall { _tx: Bytes::copy_from_slice(payload) }
                .abi_encode()
                .into(),
            access_list: Default::default(),
        };
        let signature = signer.sign_hash_sync(&tx.signature_hash())?;
        let network = TxEnvelope::Eip1559(tx.into_signed(signature)).encoded_2718();
        let hash = *p.send_raw_transaction(&network).await?.tx_hash();
        let blob = Bytes::copy_from_slice(payload);
        let saved = receipt(p, hash).await?;
        ensure!(saved.status(), "saveForcedInclusion reverted: {hash}");
        Ok((saved, blob, fee))
    }

    /// Sends from the Inbox owner; returns the L1 block that holds it.
    pub async fn set_min_total_stake(&self, value: U256) -> Result<u64> {
        let p = &self.anvil.provider;
        let owner = view(p, self.inbox, EtnaInbox::ownerCall {}, None).await?;
        let call = EtnaInbox::setMinTotalStakeCall { _value: value };
        let receipt = transact(p, owner, self.inbox, call.abi_encode()).await?;
        ensure!(
            view(p, self.inbox, EtnaInbox::minTotalStakeCall {}, None).await? == value,
            "setMinTotalStake did not store {value}"
        );
        receipt.block_number.context("setMinTotalStake receipt without a block")
    }

    /// Sends from the Inbox owner; returns the L1 block that holds it.
    pub async fn set_fallback_keys(&self, keys: &FallbackKeys) -> Result<u64> {
        let p = &self.anvil.provider;
        let owner = view(p, self.inbox, EtnaInbox::ownerCall {}, None).await?;
        let call = EtnaInbox::setFallbackKeysCall {
            _keys: keys
                .keys()
                .iter()
                .map(|key| IEtnaInbox::FallbackKey { ckPrefix: key.prefix(), ckX: key.x() })
                .collect(),
        };
        let receipt = transact(p, owner, self.inbox, call.abi_encode()).await?;
        ensure!(
            view(p, self.inbox, EtnaInbox::fallbackKeysHashCall {}, None).await? == keys.hash(),
            "setFallbackKeys did not store {}",
            keys.hash()
        );
        receipt.block_number.context("setFallbackKeys receipt without a block")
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

/// Mines `calls`, `(sender, to, input)`, in one L1 block, as one governance proposal does;
/// returns it. Gas is estimated against the state before any call; mining resumes at 1 block/s.
pub async fn transact_in_one_block(
    provider: &RootProvider,
    calls: &[(Address, Address, Vec<u8>)],
) -> Result<u64> {
    let mut requests = Vec::with_capacity(calls.len());
    for (sender, to, input) in calls {
        let mut request =
            TransactionRequest::default().from(*sender).to(*to).input(input.clone().into());
        let estimate = provider.estimate_gas(request.clone()).await?;
        request.gas = Some(estimate.saturating_add(estimate / 5));
        requests.push(request);
    }
    test_harness::set_interval_mining(provider, 0).await?;
    let sent = async {
        let mut hashes = Vec::with_capacity(requests.len());
        for request in requests {
            hashes.push(*provider.send_transaction(request).await?.tx_hash());
        }
        mine_l1_blocks(provider, 1).await?;
        Ok::<_, anyhow::Error>(hashes)
    }
    .await;
    test_harness::set_interval_mining(provider, 1).await?;
    let mut block = None;
    for hash in sent? {
        let mined = receipt(provider, hash).await?;
        ensure!(mined.status(), "proposal action {hash} reverted");
        let number = mined.block_number.context("proposal action receipt without a block")?;
        ensure!(
            block.is_none_or(|b| b == number),
            "proposal actions span blocks {block:?}, {number}"
        );
        block = Some(number);
    }
    block.context("an empty proposal")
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

async fn proxy(
    provider: &RootProvider,
    sender: Address,
    implementation: Address,
    data: Bytes,
) -> Result<Address> {
    deploy(
        provider,
        sender,
        include_str!("../fixtures/contracts/ERC1967Proxy.json"),
        ERC1967Proxy::constructorCall { _logic: implementation, _data: data }.abi_encode(),
    )
    .await
}

async fn deploy(
    provider: &RootProvider,
    sender: Address,
    artifact: &str,
    constructor: Vec<u8>,
) -> Result<Address> {
    let value: serde_json::Value = serde_json::from_str(artifact)?;
    let mut code = value["bytecode"]["object"]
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

pub async fn view<C: SolCall>(
    provider: &RootProvider,
    to: Address,
    call: C,
    pin: Option<BlockId>,
) -> Result<C::Return> {
    let request = TransactionRequest::default().to(to).input(call.abi_encode().into());
    let operation = provider.call(request);
    let bytes = match pin {
        Some(pin) => operation.block(pin).await?,
        None => operation.await?,
    };
    Ok(C::abi_decode_returns(&bytes)?)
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

/// Lands `request` with the dummy proof as `signer`; returns the receipt, even a reverted one.
pub async fn land_as(
    provider: &RootProvider,
    signer: PrivateKeySigner,
    request: &lander::ProofRequest,
) -> Result<TransactionReceipt> {
    use lander::tx::LandingSender;
    let config = lander::config::TxManagerConfig {
        receipt_query_interval: std::time::Duration::from_millis(50),
        ..Default::default()
    };
    let chain_id = provider.get_chain_id().await?;
    let sender = lander::tx::TxSender::new(provider.clone(), signer, config, chain_id).await?;
    let landed = sender.land(&request.batch, &Bytes::from_static(&[0])).await?;
    receipt(provider, landed.transaction_hash).await
}

pub async fn land(
    provider: &RootProvider,
    request: &lander::ProofRequest,
) -> Result<TransactionReceipt> {
    land_as(provider, dev_signer(), request).await
}

/// Skips gas estimation, so a call the Inbox now rejects is still mined, as a revert.
pub async fn land_unestimated(
    provider: &RootProvider,
    request: &lander::ProofRequest,
    gas: u64,
) -> Result<TransactionReceipt> {
    use alloy::{network::EthereumWallet, providers::ProviderBuilder};
    let batch = &request.batch;
    let wallet = ProviderBuilder::new()
        .wallet(EthereumWallet::from(dev_signer()))
        .connect_provider(provider.clone());
    let mut tx = TransactionRequest::default()
        .to(batch.snapshot.inbox)
        .input(lander::tx::land_calldata(batch, &Bytes::from_static(&[0])).into())
        .gas_limit(gas);
    tx.sidecar = Some(batch.blobs.sidecar.clone());
    tx.populate_blob_hashes();
    let hash = *wallet.send_transaction(tx).await?.tx_hash();
    receipt(provider, hash).await
}
