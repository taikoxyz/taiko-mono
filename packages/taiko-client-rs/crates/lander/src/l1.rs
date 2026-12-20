//! Hash-pinned Inbox reads and authentication of the reference's L1 header chain.

use abci::{
    AccountWitness, AnchorState, ChainParams, GenerationRecord, GenesisRecord,
    envelope::AnchorWitness,
    fallback::{FallbackKeys, fetch_fallback_keys},
    l1::{
        header::RawL1Header,
        layout::{inbox, word_u48},
        mpt::{verify_account_absence, verify_account_witness},
        source::{L1Source as AnchorSource, RpcL1Source},
        witness::{
            WitnessError, claimed_start_height, verify_anchor_witness, verify_genesis_inbox,
        },
    },
    staking::{self, StakingWords},
    switch::StartCheckpointError,
};
use alloy::sol_types::SolCall;
use alloy_consensus::Header;
use alloy_eips::{BlockId, BlockNumberOrTag};
use alloy_primitives::{Address, B256, U256};
use alloy_provider::{Provider, RootProvider};
use alloy_rpc_types::TransactionRequest;
use async_trait::async_trait;
use serde::{Deserialize, Serialize};
use std::{collections::BTreeMap, time::Duration};

use crate::{
    contracts::IEtnaInbox,
    error::{LanderError, Result, sanitized_rpc_error},
    types::LandingSnapshot,
};

/// EIP-2935's block-hash retention window, as enforced by the pinned Inbox.
const REFERENCE_WINDOW: u64 = 8191;
/// EIP-2935 system contract, matching the Inbox's pinned reference-hash resolver.
const HISTORY_STORAGE_ADDRESS: Address =
    alloy_primitives::address!("0000f90827f1c53a10cb7a02335b175320002935");
/// Within this many blocks the Inbox uses BLOCKHASH rather than the history contract.
const BLOCKHASH_WINDOW: u64 = 256;
/// Bounds a long-outage reference chain before allocating or issuing its reads.
pub(crate) const MAX_REFERENCE_HEADERS: u64 = 131_072;

/// Whether the reference is older than the pinned Inbox's EIP-2935 window at this L1 block.
pub(crate) fn reference_expired(reference: u64, at_block: u64) -> bool {
    at_block.saturating_sub(reference) > REFERENCE_WINDOW
}

/// The oldest L1 block of the reference chain from `tip` down to the oldest of `anchors`.
///
/// `Safety` without anchors, `Temporary` while `tip` is below the newest anchor, `Capacity` for
/// more than `max_headers` headers. Anchors never regress, so a shorter batch cannot shorten it.
pub(crate) fn reference_floor(anchors: &[AnchorState], tip: u64, max_headers: u64) -> Result<u64> {
    let min = anchors
        .iter()
        .map(|a| a.number)
        .min()
        .ok_or_else(|| LanderError::Safety("reference without anchors".into()))?;
    let max = anchors.iter().map(|a| a.number).max().expect("nonempty anchors");
    if tip < max {
        return Err(LanderError::Temporary(format!(
            "finalized L1 reference {tip} has not reached consumed anchor {max}"
        )));
    }
    if tip - min >= max_headers {
        return Err(LanderError::Capacity(format!(
            "reference chain {} headers exceeds {max_headers}",
            tip - min + 1
        )));
    }
    Ok(min)
}

/// Execution parent plus the timestamp needed by the Etna base-fee rule.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ParentContext {
    /// Header authenticated against the Inbox checkpoint.
    pub header: Header,
    /// Timestamp of the parent's parent; zero for genesis.
    pub grandparent_timestamp: u64,
}

/// What the deployment reads establish about the executing Inbox.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Deployment {
    /// The Inbox's `maxBatchBlocks`; a larger landing reverts `BatchTooLarge`.
    pub max_batch_blocks: u64,
}

/// Read-only L1/L2 boundary used by batch assembly and transaction reconciliation.
#[async_trait]
pub trait LandingSource: Send + Sync {
    /// Obtain all Inbox facts at one canonical L1 block hash.
    async fn snapshot(&self) -> Result<LandingSnapshot>;
    /// Authenticate the checkpoint's EL parent and its preceding timestamp.
    async fn parent_header(&self, snapshot: &LandingSnapshot) -> Result<ParentContext>;
    /// The EIP-1967 implementation slot proof of `proxy` at S, carried by the first switching
    /// proof; the builder verifies it.
    async fn start_proxy_witness(
        &self,
        _snapshot: &LandingSnapshot,
        _proxy: Address,
    ) -> Result<Option<AccountWitness>> {
        Ok(None)
    }
    /// Read an untrusted public execution header; the builder verifies checkpoint ancestry.
    async fn execution_header(&self, number: u64) -> Result<Header>;
    /// The anchor of the generation's start o (R after a recovery, `L1_0` at generation zero).
    /// Only its number serves a block rule.
    async fn start_anchor(&self, snapshot: &LandingSnapshot) -> Result<AnchorState>;
    /// Proof of [`starting_slots`] under `reference`, read pinned to its canonical hash; the
    /// builder verifies it with [`verify_starting_inbox`].
    async fn starting_inbox_witness(
        &self,
        reference: &RawL1Header,
        start_height: u64,
        generation: u64,
    ) -> Result<AnchorWitness>;
    /// The fallback key list hashing to `hash`, read at L1 block `at` (number `at_number`) with a
    /// log scan down to `from_block`. Any failure is [`LanderError::Temporary`], never `Safety`:
    /// the fault is the node's own L1.
    async fn fallback_keys(
        &self,
        hash: B256,
        at: B256,
        at_number: u64,
        from_block: u64,
    ) -> Result<FallbackKeys>;
    /// Unverified `EtnaStaking` proofs of `slots` after L2 block `block_hash`, pinned to that
    /// hash ([`verify_staking_witness`] checks them). A failed read, e.g. pruned state, is
    /// [`LanderError::Temporary`].
    async fn staking_witness(&self, block_hash: B256, slots: &[B256]) -> Result<AccountWitness>;
    /// Descending raw L1 headers from the finalized tip below the snapshot down to the oldest
    /// anchor ([`reference_floor`]). Fetch only: the caller verifies links, anchors and tip.
    async fn reference(
        &self,
        snapshot: &LandingSnapshot,
        anchors: &[AnchorState],
    ) -> Result<Vec<RawL1Header>>;
    /// Authenticate the V1 deployment and its `configHash()`, and read `maxBatchBlocks`.
    async fn deployment(&self, snapshot: &LandingSnapshot) -> Result<Deployment>;
    /// The canonical L1 hash at a requested number, including receipt blocks.
    async fn canonical_hash(&self, number: u64) -> Result<B256>;
    /// The Inbox proof of `height`'s slot 257 record under the snapshot's block ([`landed`]).
    async fn landing_witness(
        &self,
        snapshot: &LandingSnapshot,
        height: u64,
    ) -> Result<AccountWitness>;
    /// Reject a reference that is no longer canonical, past, or retained.
    async fn validate_reference(
        &self,
        snapshot: &LandingSnapshot,
        number: u64,
        hash: B256,
    ) -> Result<()>;
}

/// Public RPC adapter; all mutable Inbox reads use EIP-1898's canonical hash selector.
#[derive(Clone, Debug)]
pub struct RpcLandingSource {
    /// L1 public provider.
    l1: RootProvider,
    /// L2 public provider; Engine API access is unnecessary.
    l2: RootProvider,
    /// Existing raw-header and EIP-1186 adapter.
    anchors: RpcL1Source,
    /// Authenticated chain configuration and expected contract identities.
    params: ChainParams,
    /// How long a head whose Inbox proof fails under its own header is re-read.
    head_proof_grace: Duration,
}

impl RpcLandingSource {
    /// Wrap public providers whose HTTP deadlines are configured by the caller.
    pub fn new(l1: RootProvider, l2: RootProvider, params: ChainParams) -> Self {
        Self {
            anchors: RpcL1Source::new(l1.clone()),
            l1,
            l2,
            params,
            head_proof_grace: HEAD_PROOF_GRACE,
        }
    }

    /// Waits until own finalized L1 proves the snapshot's generation before recovery start
    /// discovery.
    async fn recovery_finality(&self, generation: u64) -> Result<()> {
        let finalized = self.anchors.finalized_number().await.map_err(anchor_error)?;
        let anchor = self.anchor_at(finalized).await?;
        if self.anchors.canonical_hash(finalized).await.map_err(anchor_error)? != anchor.hash {
            return Err(LanderError::Temporary(
                "finalized recovery observation changed; refresh L1 snapshot".into(),
            ));
        }
        match anchor.inbox.recovery_generation.cmp(&generation) {
            std::cmp::Ordering::Less => Err(LanderError::Temporary(format!(
                "recovery generation {generation} is not finalized"
            ))),
            std::cmp::Ordering::Greater => Err(LanderError::Temporary(
                "finalized recovery generation advanced; refresh L1 snapshot".into(),
            )),
            std::cmp::Ordering::Equal => Ok(()),
        }
    }

    /// Override [`HEAD_PROOF_GRACE`], the re-read window for an unverifiable head proof.
    #[cfg(test)]
    pub(crate) fn with_head_proof_grace(mut self, grace: Duration) -> Self {
        self.head_proof_grace = grace;
        self
    }

    /// Whether the head may be re-read after an unverifiable Inbox proof ([`HEAD_PROOF_GRACE`]).
    /// Both proofs of one snapshot share `deadline`, started by the first such observation; a
    /// nonzero grace always permits at least one re-read.
    async fn reread_within_grace(
        &self,
        deadline: &mut Option<tokio::time::Instant>,
        l1_block: u64,
    ) -> bool {
        let now = tokio::time::Instant::now();
        if now >= *deadline.get_or_insert(now + self.head_proof_grace) {
            return false;
        }
        tracing::warn!(
            l1_block,
            "Inbox proof does not verify under the head's own header; re-reading the head"
        );
        tokio::time::sleep(HEAD_PROOF_RETRY).await;
        true
    }

    /// Decode and independently hash one public EL header.
    async fn el_header(&self, number: u64) -> Result<Header> {
        let response: Option<serde_json::Value> = self
            .l2
            .raw_request("eth_getBlockByNumber".into(), (BlockNumberOrTag::Number(number), false))
            .await
            .map_err(rpc_error)?;
        let value = response
            .ok_or_else(|| LanderError::Unavailable(format!("EL parent header {number}")))?;
        let hash: B256 = serde_json::from_value(
            value
                .get("hash")
                .cloned()
                .ok_or_else(|| LanderError::Safety("EL header lacks hash".into()))?,
        )
        .map_err(|e| LanderError::Safety(format!("EL hash: {e}")))?;
        let header: Header = serde_json::from_value(value)
            .map_err(|e| LanderError::Safety(format!("EL header: {e}")))?;
        if header.number != number || header.hash_slow() != hash {
            return Err(LanderError::Safety(format!("EL header {number} number/hash mismatch")));
        }
        Ok(header)
    }

    /// Obtain a proof of historical Inbox facts under the independently verified raw header.
    async fn anchor_at(&self, number: u64) -> Result<AnchorState> {
        let l1_header = self.anchors.header(number).await.map_err(anchor_error)?;
        let witness = self
            .anchors
            .account_witness(self.params.inbox, &inbox::anchor_slots(), number)
            .await
            .map_err(anchor_error)?;
        verify_anchor_witness(&AnchorWitness { l1_header, inbox: witness }, self.params.inbox)
            .map_err(|e| LanderError::Safety(format!("parent anchor {number}: {e}")))
    }
}

/// How long to re-read the head after first seeing an Inbox proof that fails under its header.
///
/// Some endpoints (anvil) answer block `n`'s proofs from state `n + 1` is still extending.
/// Re-reading only delays the safety stop for an endpoint that stays inconsistent.
pub const HEAD_PROOF_GRACE: Duration = Duration::from_secs(5);
/// Pause between head re-reads within the grace.
const HEAD_PROOF_RETRY: Duration = Duration::from_millis(100);

#[async_trait]
impl LandingSource for RpcLandingSource {
    async fn snapshot(&self) -> Result<LandingSnapshot> {
        let mut proof_mismatch_deadline = None;
        loop {
            let latest = self.l1.get_block_number().await.map_err(rpc_error)?;
            let raw = self.anchors.header_hash_pinned(latest).await.map_err(anchor_error)?;
            let l1_chain_id: U256 =
                self.l1.raw_request("eth_chainId".into(), ()).await.map_err(rpc_error)?;
            if l1_chain_id != self.params.l1_chain_id {
                return Err(LanderError::Configuration(format!(
                    "L1 endpoint chain id {l1_chain_id}, configured {}",
                    self.params.l1_chain_id
                )));
            }
            let l2_chain_id: U256 =
                self.l2.raw_request("eth_chainId".into(), ()).await.map_err(rpc_error)?;
            let l2_chain_id: u64 = l2_chain_id.try_into().map_err(|_| {
                LanderError::Configuration(
                    "L2 chain id exceeds the supported uint64 EVM chain range".into(),
                )
            })?;
            if l2_chain_id != self.params.l2_chain_id {
                return Err(LanderError::Configuration(format!(
                    "L2 endpoint chain id {l2_chain_id}, configured {}",
                    self.params.l2_chain_id
                )));
            }
            let witness = self
                .anchors
                .account_witness_hash_canonical(self.params.inbox, &snapshot_slots(), raw.hash())
                .await
                .map_err(anchor_error)?;
            let unverifiable = witness.address == self.params.inbox &&
                verify_account_witness(raw.state_root(), &witness, &snapshot_slots()).is_err();
            if unverifiable && self.reread_within_grace(&mut proof_mismatch_deadline, latest).await
            {
                continue;
            }
            let storage = verify_account_witness(raw.state_root(), &witness, &snapshot_slots())
                .map_err(|e| LanderError::Safety(format!("Inbox snapshot proof: {e}")))?;
            let height = word_u48(
                storage.get(inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT)).expect("verified slot"),
                0,
            );
            let start =
                word_u48(storage.get(inbox::generation_slots(0)[0]).expect("verified slot"), 0);
            let landing_slots = snapshot_landing_slots(start, height);
            let witness = self
                .anchors
                .account_witness_hash_canonical(self.params.inbox, &landing_slots, raw.hash())
                .await
                .map_err(anchor_error)?;
            // The second proof can see the same not-yet-stored head state as the first.
            let unverifiable = witness.address == self.params.inbox &&
                verify_account_witness(raw.state_root(), &witness, &landing_slots).is_err();
            if unverifiable && self.reread_within_grace(&mut proof_mismatch_deadline, latest).await
            {
                continue;
            }
            let mut snapshot =
                decode_snapshot(raw, witness, l1_chain_id, l2_chain_id, &self.params)?;
            if snapshot.generation != 0 {
                self.recovery_finality(snapshot.generation).await?;
                let witness = abci::recovery::authenticate_recovery_with_headers(
                    &self.anchors,
                    &self.params,
                    snapshot.generation,
                    |height| async move {
                        self.el_header(height).await.map(Some).map_err(|error| {
                            if error.is_retryable() {
                                abci::recovery::RecoveryError::Unavailable(error.to_string())
                            } else {
                                abci::recovery::RecoveryError::Invalid(error.to_string())
                            }
                        })
                    },
                )
                .await
                .map_err(recovery_error)?;
                snapshot.recovery = Some(
                    abci::recovery::verify_recovery_witness(&witness, &self.params)
                        .map_err(recovery_error)?,
                );
                snapshot.recovery_witness = Some(alloy_rlp::encode(&witness).into());
            }
            authenticate_snapshot(&snapshot, &self.params)?;
            return Ok(snapshot);
        }
    }

    async fn parent_header(&self, snapshot: &LandingSnapshot) -> Result<ParentContext> {
        let header = self.el_header(snapshot.checkpoint_height).await?;
        if header.hash_slow() != snapshot.checkpoint_hash {
            return Err(LanderError::Safety(format!(
                "EL checkpoint {} contradicts Inbox {}",
                snapshot.checkpoint_height, snapshot.checkpoint_hash
            )));
        }
        let grandparent_timestamp = if header.number == 0 {
            0
        } else {
            let preceding = self.el_header(header.number - 1).await?;
            if preceding.hash_slow() != header.parent_hash {
                return Err(LanderError::Safety("EL checkpoint ancestry is inconsistent".into()));
            }
            preceding.timestamp
        };
        Ok(ParentContext { header, grandparent_timestamp })
    }

    /// Hash-pin the EIP-1186 read to S and retain every MPT node for the external proof backend.
    async fn start_proxy_witness(
        &self,
        snapshot: &LandingSnapshot,
        proxy: Address,
    ) -> Result<Option<AccountWitness>> {
        let response = self
            .l2
            .get_proof(proxy, vec![crate::types::IMPLEMENTATION_SLOT])
            .block_id(BlockId::hash_canonical(snapshot.genesis.genesis_hash))
            .await
            .map_err(rpc_error)?;
        Ok(Some(account_witness(response)))
    }

    /// Return public EL data for pure checkpoint-bound history authentication.
    async fn execution_header(&self, number: u64) -> Result<Header> {
        self.el_header(number).await
    }

    async fn start_anchor(&self, snapshot: &LandingSnapshot) -> Result<AnchorState> {
        self.anchor_at(snapshot.recovery.as_ref().map_or(snapshot.genesis.l1_0, |r| r.l1_number))
            .await
    }

    /// One EIP-1186 read of the starting slots at the reference hash.
    async fn starting_inbox_witness(
        &self,
        reference: &RawL1Header,
        start_height: u64,
        generation: u64,
    ) -> Result<AnchorWitness> {
        let inbox = self
            .anchors
            .account_witness_hash_canonical(
                self.params.inbox,
                &starting_slots(start_height, generation),
                reference.hash(),
            )
            .await
            .map_err(anchor_error)?;
        Ok(AnchorWitness { l1_header: reference.clone(), inbox })
    }

    /// Errors name only the hash: RPC errors can carry endpoint credentials.
    async fn fallback_keys(
        &self,
        hash: B256,
        at: B256,
        at_number: u64,
        from_block: u64,
    ) -> Result<FallbackKeys> {
        fetch_fallback_keys(&self.anchors, self.params.inbox, hash, at, at_number, from_block)
            .await
            .map_err(|_| LanderError::Temporary(format!("fallback key list {hash} unavailable")))
    }

    /// One hash-pinned EIP-1186 read of the configured staking proxy.
    async fn staking_witness(&self, block_hash: B256, slots: &[B256]) -> Result<AccountWitness> {
        l2_staking_witness(&self.l2, self.params.staking, block_hash, slots).await
    }

    async fn reference(
        &self,
        snapshot: &LandingSnapshot,
        anchors: &[AnchorState],
    ) -> Result<Vec<RawL1Header>> {
        let tip = self
            .anchors
            .finalized_number()
            .await
            .map_err(anchor_error)?
            .min(snapshot.l1_block_number.saturating_sub(1));
        let min = reference_floor(anchors, tip, MAX_REFERENCE_HEADERS)?;
        let mut headers =
            Vec::with_capacity(usize::try_from(tip - min + 1).expect("bounded header count"));
        for number in (min..=tip).rev() {
            headers.push(self.anchors.header(number).await.map_err(anchor_error)?);
        }
        Ok(headers)
    }

    /// Three `eth_call`s at one canonical L1 block; no code read, since no rule pins the
    /// implementation. The matching config hash also shows the Inbox is initialized.
    async fn deployment(&self, snapshot: &LandingSnapshot) -> Result<Deployment> {
        authenticate_snapshot(snapshot, &self.params)?;
        macro_rules! read {
            ($call:ident) => {{
                let call = IEtnaInbox::$call {};
                let bytes = self
                    .l1
                    .call(
                        TransactionRequest::default()
                            .to(snapshot.inbox)
                            .input(call.abi_encode().into()),
                    )
                    .block(BlockId::hash_canonical(snapshot.l1_block_hash))
                    .await
                    .map_err(rpc_error)?;
                IEtnaInbox::$call::abi_decode_returns(&bytes)
                    .map_err(|_| LanderError::Configuration("invalid Inbox ABI response".into()))?
            }};
        }
        let chain = read!(l2ChainIdCall);
        let config = read!(configHashCall);
        if chain != snapshot.l2_chain_id || config != self.params.config_hash() {
            return Err(LanderError::Configuration(
                "Inbox deployment/configuration mismatch".into(),
            ));
        }
        Ok(Deployment { max_batch_blocks: read!(maxBatchBlocksCall) })
    }

    async fn canonical_hash(&self, number: u64) -> Result<B256> {
        self.anchors.canonical_hash(number).await.map_err(anchor_error)
    }

    async fn landing_witness(
        &self,
        snapshot: &LandingSnapshot,
        height: u64,
    ) -> Result<AccountWitness> {
        self.anchors
            .account_witness_hash_canonical(
                self.params.inbox,
                &inbox::landing_record_slots(height),
                snapshot.l1_block_hash,
            )
            .await
            .map_err(anchor_error)
    }

    async fn validate_reference(
        &self,
        snapshot: &LandingSnapshot,
        number: u64,
        hash: B256,
    ) -> Result<()> {
        if number >= snapshot.l1_block_number || reference_expired(number, snapshot.l1_block_number)
        {
            return Err(LanderError::Stale(format!(
                "L1 reference {number} is unavailable at L1 {}",
                snapshot.l1_block_number
            )));
        }
        if self.canonical_hash(number).await? != hash {
            return Err(LanderError::Stale(format!("L1 reference {number} is no longer canonical")));
        }
        if snapshot.l1_block_number - number > BLOCKHASH_WINDOW {
            let call = TransactionRequest::default()
                .to(HISTORY_STORAGE_ADDRESS)
                .input(U256::from(number).to_be_bytes::<32>().to_vec().into());
            let bytes = self
                .l1
                .call(call)
                .block(BlockId::hash_canonical(snapshot.l1_block_hash))
                .await
                .map_err(rpc_error)?;
            if bytes.len() != 32 || B256::from_slice(&bytes) != hash || hash.is_zero() {
                return Err(LanderError::Stale(format!(
                    "EIP-2935 history does not serve L1 reference {number} at snapshot {}",
                    snapshot.l1_block_number
                )));
            }
        }
        Ok(())
    }
}

/// On a switching network, checks that the L1 SignalService checkpoint at S holds
/// `start_state_root`, the state root of the EL header whose hash is the start's. Only checkpoint
/// import at s = S needs it; the hash field is always zero. A failed read is retryable; a mismatch
/// is `Safety`.
pub(crate) async fn verify_start_checkpoint<L: AnchorSource + ?Sized>(
    l1: &L,
    params: &ChainParams,
    snapshot: &LandingSnapshot,
    start_state_root: B256,
) -> Result<()> {
    if params.switch.is_none() {
        return Ok(());
    }
    let start = snapshot.genesis.genesis_height;
    let checkpoint =
        abci::switch::start_checkpoint(l1, snapshot.inbox, start, snapshot.l1_block_hash)
            .await
            .map_err(|error| match error {
                StartCheckpointError::L1(error) => anchor_error(error),
                StartCheckpointError::InvalidSignalService => {
                    LanderError::Configuration(error.to_string())
                }
                StartCheckpointError::InvalidCheckpoint => LanderError::Safety(error.to_string()),
            })?;
    if checkpoint.blockNumber.to::<u64>() != start ||
        checkpoint.stateRoot.is_zero() ||
        checkpoint.stateRoot != start_state_root
    {
        return Err(LanderError::Safety(
            "SignalService checkpoint contradicts the start's height or state root".into(),
        ));
    }
    Ok(())
}

/// Prove the deployment, generation 0's record and checkpoint. Read maxAnchorAge from that record.
pub fn snapshot_slots() -> Vec<B256> {
    let mut slots = inbox::deployment_slots();
    slots.extend(inbox::anchor_slots());
    slots.sort_unstable();
    slots.dedup();
    slots
}

/// The starting Inbox slots a batch proves under its reference header: the genesis slots of the
/// Etna start `start` and `generation`'s record (slot 258). No anchor slot.
pub fn starting_slots(start: u64, generation: u64) -> Vec<B256> {
    let mut slots = inbox::genesis_slots(start);
    slots.extend(inbox::generation_slots(generation));
    slots.sort_unstable();
    slots.dedup();
    slots
}

/// Fixed Inbox facts plus the exact retained landing records at the Etna start `start` and at the
/// supplied checkpoint.
pub fn snapshot_landing_slots(start: u64, height: u64) -> Vec<B256> {
    let mut slots = snapshot_slots();
    slots.extend(inbox::landing_record_slots(start));
    slots.extend(inbox::landing_record_slots(height));
    slots.sort_unstable();
    slots.dedup();
    slots
}

/// Whether a landing ended at `height` on the snapshot's settled history: the checkpoint or an
/// ancestor through slot 257 parent links, whose own record is valid too, as export requires
/// (DATA-5.3-4). A rollback can strand an old record off that chain, so a record alone does not
/// count. The snapshot proves the checkpoint's record; each record below it costs one proof, and
/// none is read while the checkpoint is at or below `height`.
pub(crate) async fn landed<L: LandingSource + ?Sized>(
    l1: &L,
    snapshot: &LandingSnapshot,
    height: u64,
) -> Result<bool> {
    let start = snapshot.start_height();
    if height <= start || height > snapshot.checkpoint_height {
        return Ok(false);
    }
    if height == snapshot.checkpoint_height {
        return Ok(true);
    }
    let mut at = snapshot.checkpoint_parent();
    while at >= height {
        let slots = inbox::landing_record_slots(at);
        let witness = l1.landing_witness(snapshot, at).await?;
        if witness.address != snapshot.inbox {
            return Err(LanderError::Safety("landing record proof names another Inbox".into()));
        }
        let storage = verify_account_witness(snapshot.l1_header.state_root(), &witness, &slots)
            .map_err(|e| LanderError::Safety(format!("Inbox landing record proof: {e}")))?;
        let record =
            inbox::LandingRecord::decode(slots.map(|slot| storage.get(slot).expect("verified")))
                .filter(|r| r.valid_at(at, start) && r.generation == snapshot.generation)
                .ok_or_else(|| {
                    LanderError::Safety(format!("settled landing {at} has no valid record"))
                })?;
        if at == height {
            return Ok(true);
        }
        // `valid_at` puts the parent in [start, at), so the walk ends.
        at = record.parent_height;
    }
    Ok(false)
}

/// Decode all snapshot fields from an address-bound proof under the exact raw canonical header.
pub(crate) fn decode_snapshot(
    raw: RawL1Header,
    witness: AccountWitness,
    l1_chain_id: U256,
    l2_chain_id: u64,
    params: &ChainParams,
) -> Result<LandingSnapshot> {
    if witness.address != params.inbox {
        return Err(LanderError::Safety("snapshot proof names another Inbox".into()));
    }
    let height = witness
        .storage
        .iter()
        .find(|proof| proof.slot == inbox::slot(inbox::LAST_CHECKPOINT_HEIGHT))
        .map(|proof| word_u48(proof.value, 0))
        .ok_or_else(|| LanderError::Safety("snapshot checkpoint slot missing".into()))?;
    let start = claimed_start_height(&witness)
        .ok_or_else(|| LanderError::Safety("snapshot start slot missing".into()))?;
    let storage =
        verify_account_witness(raw.state_root(), &witness, &snapshot_landing_slots(start, height))
            .map_err(|e| LanderError::Safety(format!("Inbox snapshot proof: {e}")))?;
    let word = |slot| storage.get(inbox::slot(slot)).expect("verified snapshot slot");
    let (genesis, _, _) = verify_genesis_inbox(
        raw.state_root(),
        &project_witness(&witness, &inbox::genesis_slots(start)),
        params.inbox,
    )
    .map_err(|e| match e {
        WitnessError::Mpt(_) |
        WitnessError::WrongContract { .. } |
        WitnessError::ReservedBits { .. } |
        WitnessError::InvalidGenerationRecord |
        WitnessError::InvalidStartLanding => {
            LanderError::Safety(format!("snapshot genesis/generation proof: {e}"))
        }
        _ => LanderError::Configuration(format!("Inbox genesis record is invalid: {e}")),
    })?;
    if genesis.config_hash != params.config_hash() {
        return Err(LanderError::Configuration(
            "Inbox configuration hash differs from the built-in chain id, staking proxy and U"
                .into(),
        ));
    }
    if genesis.genesis_height != 0 && params.switch.is_none() {
        return Err(LanderError::Configuration(
            "nonzero Etna start requires switch configuration".into(),
        ));
    }
    if word(inbox::LAST_CHECKPOINT_HEIGHT) >> 48 != U256::ZERO {
        return Err(LanderError::Safety(
            "snapshot packed checkpoint height sets reserved bits".into(),
        ));
    }
    let generation = word_u48(word(inbox::RECOVERY_GENERATION), 0);
    // Slot 257 record. A landing may end at any height, so only the Etna start bounds it.
    let record = inbox::LandingRecord::decode(
        inbox::landing_record_slots(height)
            .map(|slot| storage.get(slot).expect("verified landing slot")),
    )
    .filter(|record| {
        record.valid_at(height, genesis.genesis_height) &&
            record.el_hash == B256::from(word(inbox::LAST_CHECKPOINT_HASH)) &&
            record.generation <= generation &&
            (height != genesis.genesis_height || record.el_hash == genesis.genesis_hash)
    })
    .ok_or_else(|| LanderError::Safety("invalid checkpoint landing record".into()))?;
    Ok(LandingSnapshot {
        l1_block_hash: raw.hash(),
        l1_block_number: raw.number(),
        l1_chain_id,
        l2_chain_id,
        inbox: params.inbox,
        recovery: None,
        recovery_witness: None,
        generation,
        checkpoint_height: height,
        checkpoint_hash: word(inbox::LAST_CHECKPOINT_HASH).into(),
        checkpoint_comet_hash: record.comet_hash,
        config_hash: genesis.config_hash,
        genesis,
        l1_header: raw,
        inbox_witness: witness,
    })
}

/// Verifies a batch's starting Inbox proof under its reference header and returns the genesis
/// record and `generation`'s record.
///
/// These words are write-once, so the reference proves what every later block reads. Any failure
/// is `Safety`.
pub fn verify_starting_inbox(
    witness: &AnchorWitness,
    reference: &RawL1Header,
    generation: u64,
    inbox_address: Address,
) -> Result<(GenesisRecord, GenerationRecord)> {
    if witness.l1_header.hash() != reference.hash() {
        return Err(LanderError::Safety("starting proof is not under the reference header".into()));
    }
    if witness.inbox.address != inbox_address {
        return Err(LanderError::Safety("starting proof names another Inbox".into()));
    }
    let root = reference.state_root();
    let start = claimed_start_height(&witness.inbox)
        .ok_or_else(|| LanderError::Safety("starting proof lacks the start slot".into()))?;
    let storage = verify_account_witness(root, &witness.inbox, &starting_slots(start, generation))
        .map_err(|e| LanderError::Safety(format!("starting Inbox proof: {e}")))?;
    let genesis_proof = project_witness(&witness.inbox, &inbox::genesis_slots(start));
    let (genesis, facts, _) = verify_genesis_inbox(root, &genesis_proof, inbox_address)
        .map_err(|e| LanderError::Safety(format!("starting genesis proof: {e}")))?;
    if facts.recovery_generation != generation {
        return Err(LanderError::Safety(format!(
            "the reference header is in generation {}, not {generation}",
            facts.recovery_generation
        )));
    }
    let generation_record = inbox::decode_generation_record(
        inbox::generation_slots(generation)
            .map(|slot| storage.get(slot).expect("verified starting slot")),
    )
    .ok_or_else(|| {
        LanderError::Safety(format!(
            "generation {generation}'s generation record sets reserved bits"
        ))
    })?;
    Ok((genesis, generation_record))
}

/// Verifies the anchor witness of checkpoint p against p's EL header and returns its anchor.
///
/// p's header (hash in slot 257) binds the anchor via extraData and `parentBeaconBlockRoot`, so
/// no L1 ancestry is needed. Every failure is `Safety`.
pub(crate) fn verify_checkpoint_anchor(
    witness: &AnchorWitness,
    header: &Header,
    generation: u64,
    inbox_address: Address,
) -> Result<AnchorState> {
    // Only the deployment-core prefix is read, whatever ruleset p ran.
    let extra = abci::rules::decode_extra_data_prefix(&header.extra_data)
        .map_err(|_| LanderError::Safety("EL checkpoint has invalid Etna extraData".into()))?;
    if extra.generation != generation {
        return Err(LanderError::Safety(
            "checkpoint execution header belongs to another generation".into(),
        ));
    }
    let anchor = verify_anchor_witness(witness, inbox_address)
        .map_err(|e| LanderError::Safety(format!("checkpoint anchor witness: {e}")))?;
    if anchor.number != extra.anchor {
        return Err(LanderError::Safety(format!(
            "checkpoint anchor witness proves L1 {}, but the checkpoint's extraData names L1 {}",
            anchor.number, extra.anchor
        )));
    }
    if header.parent_beacon_block_root != Some(anchor.state_root) {
        return Err(LanderError::Safety(
            "checkpoint anchor witness root differs from the checkpoint's parentBeaconBlockRoot"
                .into(),
        ));
    }
    if anchor.inbox.recovery_generation != generation {
        return Err(LanderError::Safety("checkpoint anchor proves another generation".into()));
    }
    Ok(anchor)
}

/// Generation zero must satisfy the minimum anchor age. Recovery verifies it with its generation
/// record's proof.
pub(crate) fn snapshot_generation(snapshot: &LandingSnapshot) -> Result<GenerationRecord> {
    match &snapshot.recovery {
        Some(recovery) => Ok(GenerationRecord {
            start_height: recovery.height,
            l1_number: recovery.l1_number,
            l1_timestamp: recovery.l1_timestamp,
            fallback_keys_hash: recovery.fallback_keys_hash,
            max_anchor_age: recovery.max_anchor_age,
        }),
        None if snapshot.generation == 0 => {
            let root = snapshot.l1_header.state_root();
            let start = snapshot.genesis.genesis_height;
            let slots = snapshot_landing_slots(start, snapshot.checkpoint_height);
            verify_account_witness(root, &snapshot.inbox_witness, &slots)
                .map_err(|e| LanderError::Safety(format!("Inbox snapshot proof: {e}")))?;
            let genesis_proof =
                project_witness(&snapshot.inbox_witness, &inbox::genesis_slots(start));
            let (_, _, generation_record) =
                verify_genesis_inbox(root, &genesis_proof, snapshot.inbox)
                    .map_err(|e| LanderError::Safety(format!("snapshot genesis proof: {e}")))?;
            if generation_record.max_anchor_age < abci::MIN_MAX_ANCHOR_AGE {
                return Err(LanderError::Configuration(format!(
                    "generation 0 maxAnchorAge is {} s, below the {} s minimum",
                    generation_record.max_anchor_age,
                    abci::MIN_MAX_ANCHOR_AGE
                )));
            }
            Ok(generation_record)
        }
        None => Err(LanderError::Safety(
            "generation requires matching recovery start and evidence".into(),
        )),
    }
}

/// The slots of one staking read: the snapshot slots, then each `missing` key-to-seat slot.
pub(crate) fn staking_slots(missing: &[Address]) -> Vec<B256> {
    staking::snapshot_slots()
        .into_iter()
        .chain(missing.iter().map(|address| staking::key_to_seat_slot(*address)))
        .collect()
}

/// Verifies the staking proofs at [`staking_slots`] under `state_root` and returns the snapshot
/// words and each `missing` key-to-seat word, unmasked.
///
/// An absent account yields all-zero words (the fallback keys sign); its witness must claim the
/// requested slots as zero. Any mismatch is [`LanderError::Safety`]: the root is authenticated.
pub(crate) fn verify_staking_witness(
    state_root: B256,
    staking: Address,
    witness: &AccountWitness,
    height: u64,
    missing: &[Address],
) -> Result<(StakingWords, BTreeMap<Address, U256>)> {
    if witness.address != staking {
        return Err(LanderError::Safety(format!(
            "staking proof at L2 {height} names {}, not the staking proxy {staking}",
            witness.address
        )));
    }
    let slots = staking_slots(missing);
    let storage = if verify_account_absence(state_root, staking, &witness.account_proof).is_ok() {
        if !witness.storage.iter().map(|proof| proof.slot).eq(slots.iter().copied()) ||
            witness.storage.iter().any(|proof| !proof.value.is_zero())
        {
            return Err(LanderError::Safety(format!(
                "staking proof at L2 {height} proves no staking account but claims other slots \
                 or nonzero words"
            )));
        }
        None
    } else {
        Some(
            verify_account_witness(state_root, witness, &slots)
                .map_err(|e| LanderError::Safety(format!("staking proof at L2 {height}: {e}")))?,
        )
    };
    let word = |slot| storage.as_ref().map_or(U256::ZERO, |s| s.get(slot).expect("verified slot"));
    let words = StakingWords::from_snapshot_values(&staking::snapshot_slots().map(word))
        .expect("every snapshot slot");
    let seats = missing
        .iter()
        .map(|address| (*address, word(staking::key_to_seat_slot(*address))))
        .collect();
    Ok((words, seats))
}

/// The fallback key list hashing to `hash`, scanned from block 0; a list hashing elsewhere is
/// `Safety`.
pub(crate) async fn obtain_fallback_list<L: LandingSource + ?Sized>(
    l1: &L,
    hash: B256,
    at: B256,
    at_number: u64,
) -> Result<FallbackKeys> {
    let keys = l1.fallback_keys(hash, at, at_number, 0).await?;
    if keys.hash() != hash {
        return Err(LanderError::Safety(format!(
            "L1 source answered the fallback key list {hash} with {}",
            keys.hash()
        )));
    }
    Ok(keys)
}

/// Unverified `eth_getProof` of `staking` at `slots`, pinned to L2 block `block_hash`.
pub async fn l2_staking_witness(
    l2: &RootProvider,
    staking: Address,
    block_hash: B256,
    slots: &[B256],
) -> Result<AccountWitness> {
    let response = l2
        .get_proof(staking, slots.to_vec())
        .block_id(BlockId::hash_canonical(block_hash))
        .await
        .map_err(rpc_error)?;
    Ok(account_witness(response))
}

/// Converts an EIP-1186 response into the witness the MPT verifier checks, keeping every node.
fn account_witness(response: alloy_rpc_types::EIP1186AccountProofResponse) -> AccountWitness {
    AccountWitness {
        address: response.address,
        nonce: response.nonce,
        balance: response.balance,
        storage_root: response.storage_hash,
        code_hash: response.code_hash,
        account_proof: response.account_proof,
        storage: response
            .storage_proof
            .into_iter()
            .map(|proof| abci::StorageProof {
                slot: proof.key.as_b256(),
                value: proof.value,
                proof: proof.proof,
            })
            .collect(),
    }
}

/// Project a previously authenticated complete proof in exactly the verifier's required order.
fn project_witness(witness: &AccountWitness, slots: &[B256]) -> AccountWitness {
    let mut projected = witness.clone();
    projected.storage = slots
        .iter()
        .map(|slot| {
            witness
                .storage
                .iter()
                .find(|proof| proof.slot == *slot)
                .expect("full slot set was verified")
                .clone()
        })
        .collect();
    projected
}

/// Recompute the snapshot from its proof so no schedule/configuration field is an unchecked hint.
pub fn authenticate_snapshot(snapshot: &LandingSnapshot, params: &ChainParams) -> Result<()> {
    let mut verified = decode_snapshot(
        snapshot.l1_header.clone(),
        snapshot.inbox_witness.clone(),
        snapshot.l1_chain_id,
        snapshot.l2_chain_id,
        params,
    )?;
    match (&snapshot.recovery, &snapshot.recovery_witness) {
        (None, None) if snapshot.generation == 0 => {}
        (Some(recovery), Some(bytes)) if snapshot.generation != 0 => {
            use alloy_rlp::Decodable;
            let mut remaining = bytes.as_ref();
            let witness = abci::recovery::RecoveryWitness::decode(&mut remaining)
                .map_err(|e| LanderError::Safety(format!("recovery evidence: {e}")))?;
            if !remaining.is_empty() || alloy_rlp::encode(&witness).as_slice() != bytes.as_ref() {
                return Err(LanderError::Safety("noncanonical recovery evidence".into()));
            }
            let (authenticated, genesis) =
                abci::recovery::verify_recovery_deployment(&witness, params)
                    .map_err(recovery_error)?;
            if genesis != snapshot.genesis ||
                &authenticated != recovery ||
                recovery.generation != snapshot.generation ||
                recovery.height > snapshot.checkpoint_height ||
                recovery.l1_number > snapshot.l1_block_number ||
                (recovery.height == snapshot.checkpoint_height &&
                    (recovery.el_hash != snapshot.checkpoint_hash ||
                        recovery.comet_hash != snapshot.checkpoint_comet_hash))
            {
                return Err(LanderError::Safety(
                    "snapshot contradicts authenticated recovery start".into(),
                ));
            }
            verified.recovery = Some(authenticated);
            verified.recovery_witness = Some(bytes.clone());
        }
        _ => {
            return Err(LanderError::Safety(
                "generation requires matching recovery start and evidence".into(),
            ))
        }
    }
    if snapshot.checkpoint_height > snapshot.start_height() || snapshot.generation == 0 {
        let packed = snapshot
            .inbox_witness
            .storage
            .iter()
            .find(|p| p.slot == inbox::landing_record_slots(verified.checkpoint_height)[0])
            .expect("decoded landing slot")
            .value;
        if word_u48(packed, 48) != snapshot.generation {
            return Err(LanderError::Safety(
                "checkpoint landing belongs to another generation".into(),
            ));
        }
    }
    if verified != *snapshot {
        return Err(LanderError::Safety(
            "snapshot fields contradict authenticated Inbox storage".into(),
        ));
    }
    Ok(())
}

/// Maps recovery errors; acquisition failures, including an EL without block c, are retryable.
fn recovery_error(error: abci::recovery::RecoveryError) -> LanderError {
    match error {
        abci::recovery::RecoveryError::Unavailable(_) |
        abci::recovery::RecoveryError::StartNotHeld { .. } => {
            LanderError::Temporary("recovery evidence unavailable from L1 or EL".into())
        }
        abci::recovery::RecoveryError::ConfigMismatch { .. } => {
            LanderError::Configuration(error.to_string())
        }
        _ => LanderError::Safety(error.to_string()),
    }
}

/// An RPC failure has no authenticated contradiction and can safely be retried.
fn rpc_error(error: alloy::transports::TransportError) -> LanderError {
    sanitized_rpc_error("public RPC", error)
}

/// Preserve the raw-header adapter's distinction between transport failures and malformed data.
fn anchor_error(error: abci::l1::source::L1Error) -> LanderError {
    use abci::l1::source::L1Error;
    match error {
        L1Error::Rpc(_) => LanderError::Temporary("L1 RPC failure".into()),
        L1Error::BlockNotFound(_) => LanderError::Temporary(error.to_string()),
        _ => LanderError::Safety(error.to_string()),
    }
}

#[cfg(test)]
#[path = "test_utils/runtime_l1.rs"]
pub(crate) mod tests;
