//! In-memory [`L1Source`], [`Engine`] implementations for tests, recording every call and
//! exposing their state behind a mutex for scripting.

use std::{
    collections::{BTreeMap, HashMap, VecDeque},
    sync::{Mutex, MutexGuard},
    time::Duration,
};

use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::{EMPTY_OMMER_ROOT_HASH, EMPTY_ROOT_HASH, Header};
use alloy_eips::{
    BlockNumberOrTag, eip7685::EMPTY_REQUESTS_HASH, eip7928::EMPTY_BLOCK_ACCESS_LIST_HASH,
};
use alloy_primitives::{Address, B64, B256, Bytes, U256, aliases::U48, keccak256};
use alloy_sol_types::SolCall;
use async_trait::async_trait;
use etna_core::staking::StakingWords;

use super::TestState;
use crate::{
    engine::{Engine, EngineError, ExecutionHistory, PayloadVerdict},
    envelope::ExecutionBlock,
    l1::{
        header::RawL1Header,
        source::{L1Error, L1Source},
    },
    switch::{ISwitchCheckpointStore, signalServiceCall},
    types::AccountWitness,
};

/// One call made to a [`MockL1`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum L1Call {
    Finalized,
    CanonicalHash(u64),
    Header(u64),
    AccountWitness { address: Address, slots: Vec<B256>, block: u64 },
    StorageAt { address: Address, slot: B256, block: u64 },
    CallAt { address: Address, input: Bytes, hash: B256 },
    InboxLogs { inbox: Address, topic0: B256, topic1: B256, from: u64, to: u64 },
    FinalizedUnzenHash { inbox: Address, hash: B256 },
}

/// One log a [`MockL1`] serves to `inbox_logs`.
#[derive(Debug)]
pub(crate) struct MockLog {
    pub(crate) block: u64,
    pub(crate) address: Address,
    pub(crate) topics: [B256; 2],
    pub(crate) data: Bytes,
}

/// The scriptable state of a [`MockL1`].
#[derive(Debug, Default)]
pub(crate) struct MockL1State {
    /// What `finalized_number` returns once `finalized_script` is empty.
    pub(crate) finalized: u64,
    /// Scripted `finalized_number` answers, popped before falling back to `finalized`.
    pub(crate) finalized_script: VecDeque<Result<u64, L1Error>>,
    /// Canonical raw headers by number.
    pub(crate) headers: BTreeMap<u64, RawL1Header>,
    /// Typed adapter failure specifically returned by the raw-header reader.
    pub(crate) header_fail: Option<L1Error>,
    /// Scripted `canonical_hash` answers, popped one per call before falling back to `headers`.
    pub(crate) canonical_script: VecDeque<Result<B256, L1Error>>,
    /// L1 state per block number, serving `account_witness` and `storage_at`.
    pub(crate) states: BTreeMap<u64, TestState>,
    /// When set, every call fails with this error.
    pub(crate) fail: Option<L1Error>,
    /// When set, every call first sleeps this long (tokio time).
    pub(crate) delay: Option<Duration>,
    /// Extra delay of proof reads only.
    pub(crate) proof_delay: Option<Duration>,
    /// Extra delay of state reads at one L1 block.
    pub(crate) block_delay: Option<(u64, Duration)>,
    /// When set, every proof read fails with this error.
    pub(crate) proof_fail: Option<L1Error>,
    /// Overrides a proof response to exercise wrong-account and wrong-slot validation.
    pub(crate) proof_override: Option<AccountWitness>,
    /// Serves proofs with a balance the account proof does not commit to.
    pub(crate) proof_tamper: bool,
    /// Like `proof_tamper`, for one account at one L1 block only.
    pub(crate) proof_tamper_at: Option<(Address, u64)>,
    /// `(inbox, value)`: the EtnaInbox's `etnaForkTime()` answer.
    pub(crate) etna_fork_time: Option<(Address, u64)>,
    /// `(inbox, hash)`: the Unzen Inbox with every proposal finalized and its
    /// `lastFinalizedBlockHash`; any other has an unfinalized proposal.
    pub(crate) unzen_finalized_hash: Option<(Address, B256)>,
    /// `(contract, calldata) -> return data`: further `call_at` answers.
    pub(crate) call_answers: BTreeMap<(Address, Bytes), Bytes>,
    /// When set, every `call_at` fails with this error.
    pub(crate) call_fail: Option<L1Error>,
    /// The logs `inbox_logs` filters; answered in block order.
    pub(crate) logs: Vec<MockLog>,
    /// When set, every `inbox_logs` query fails with this error.
    pub(crate) log_fail: Option<L1Error>,
    /// Extra delay of every `inbox_logs` query.
    pub(crate) log_delay: Option<Duration>,
    /// Fails every proof read whose slots include this slot.
    pub(crate) proof_fail_slot: Option<(B256, L1Error)>,
    /// Every call, in order.
    pub(crate) calls: Vec<L1Call>,
    /// Calls currently in progress (started, not yet answered or dropped).
    pub(crate) in_flight: usize,
    /// The most calls ever in progress at once.
    pub(crate) max_in_flight: usize,
}

/// Counts one [`MockL1`] call as in progress until dropped.
struct InFlight<'a>(&'a MockL1);

impl<'a> InFlight<'a> {
    fn new(l1: &'a MockL1) -> Self {
        let mut state = l1.state();
        state.in_flight += 1;
        state.max_in_flight = state.max_in_flight.max(state.in_flight);
        Self(l1)
    }
}

impl Drop for InFlight<'_> {
    fn drop(&mut self) {
        self.0.state().in_flight -= 1;
    }
}

/// An in-memory L1 node serving per-block [`TestState`]s with real proofs.
#[derive(Debug, Default)]
pub(crate) struct MockL1 {
    state: Mutex<MockL1State>,
}

impl MockL1 {
    /// An L1 with no blocks whose `finalized` number is `finalized`.
    pub(crate) fn new(finalized: u64) -> Self {
        let l1 = Self::default();
        l1.state().finalized = finalized;
        l1
    }

    /// Locks the state for scripting or inspection.
    pub(crate) fn state(&self) -> MutexGuard<'_, MockL1State> {
        self.state.lock().expect("mock L1 lock")
    }

    /// Makes `header` canonical at its number.
    pub(crate) fn insert_header(&self, header: RawL1Header) {
        self.state().headers.insert(header.number(), header);
    }

    /// Makes `header`, rooted at `state`, canonical and serves `state` there.
    pub(crate) fn insert_block(&self, mut header: Header, state: TestState) -> RawL1Header {
        header.state_root = state.state_root();
        let raw = RawL1Header::from(&header);
        let mut guard = self.state();
        guard.headers.insert(header.number, raw.clone());
        guard.states.insert(header.number, state);
        raw
    }

    /// Sets the `finalized` number.
    pub(crate) fn set_finalized(&self, finalized: u64) {
        self.state().finalized = finalized;
    }

    /// Every call so far, in order.
    pub(crate) fn calls(&self) -> Vec<L1Call> {
        self.state().calls.clone()
    }

    /// Serves a log of `address` with `topics` and `data` in L1 block `block`.
    pub(crate) fn insert_log(&self, block: u64, address: Address, topics: [B256; 2], data: Bytes) {
        self.state().logs.push(MockLog { block, address, topics, data });
    }

    /// Answers `inbox.signalService()` with `signal_service` and its `getCheckpoint(height)` with
    /// `(number, 0, state_root)`.
    pub(crate) fn plant_start_checkpoint(
        &self,
        inbox: Address,
        signal_service: Address,
        height: u64,
        (number, state_root): (u64, B256),
    ) {
        let call = ISwitchCheckpointStore::getCheckpointCall { blockNumber: U48::from(height) };
        let checkpoint = ISwitchCheckpointStore::Checkpoint {
            blockNumber: U48::from(number),
            blockHash: B256::ZERO,
            stateRoot: state_root,
        };
        let mut state = self.state();
        state.call_answers.insert(
            (inbox, signalServiceCall {}.abi_encode().into()),
            signalServiceCall::abi_encode_returns(&signal_service).into(),
        );
        state.call_answers.insert(
            (signal_service, call.abi_encode().into()),
            ISwitchCheckpointStore::getCheckpointCall::abi_encode_returns(&checkpoint).into(),
        );
    }

    /// The `(from, to)` block range of every `inbox_logs` query so far, in order.
    pub(crate) fn log_ranges(&self) -> Vec<(u64, u64)> {
        self.state()
            .calls
            .iter()
            .filter_map(|call| match call {
                L1Call::InboxLogs { from, to, .. } => Some((*from, *to)),
                _ => None,
            })
            .collect()
    }

    /// Sleeps for the scripted `delay`, if any (the lock is not held while sleeping).
    async fn pause(&self) {
        let delay = self.state().delay;
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
    }

    /// Sleeps for the scripted `block_delay` when `block` is its block.
    async fn pause_at(&self, block: u64) {
        let delay = self.state().block_delay;
        if let Some((slow, delay)) = delay &&
            slow == block
        {
            tokio::time::sleep(delay).await;
        }
    }

    /// Records `call` and returns the scripted failure, if any.
    fn record(&self, call: L1Call) -> Result<MutexGuard<'_, MockL1State>, L1Error> {
        let mut state = self.state();
        state.calls.push(call);
        match &state.fail {
            Some(err) => Err(err.clone()),
            None => Ok(state),
        }
    }

    /// The state at `block` holding `address`, or the error a node would give.
    fn state_at(state: &MockL1State, address: Address, block: u64) -> Result<&TestState, L1Error> {
        let at = state
            .states
            .get(&block)
            .ok_or(L1Error::BlockNotFound(BlockNumberOrTag::Number(block)))?;
        if at.has_account(address) {
            Ok(at)
        } else {
            Err(L1Error::Rpc(format!("mock L1: no account {address} at block {block}")))
        }
    }
}

#[async_trait]
impl L1Source for MockL1 {
    async fn finalized_number(&self) -> Result<u64, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let mut state = self.record(L1Call::Finalized)?;
        match state.finalized_script.pop_front() {
            Some(scripted) => scripted,
            None => Ok(state.finalized),
        }
    }

    async fn canonical_hash(&self, number: u64) -> Result<B256, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let mut state = self.record(L1Call::CanonicalHash(number))?;
        if let Some(scripted) = state.canonical_script.pop_front() {
            return scripted;
        }
        state
            .headers
            .get(&number)
            .map(RawL1Header::hash)
            .ok_or(L1Error::BlockNotFound(BlockNumberOrTag::Number(number)))
    }

    async fn header(&self, number: u64) -> Result<RawL1Header, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let state = self.record(L1Call::Header(number))?;
        if let Some(error) = &state.header_fail {
            return Err(error.clone());
        }
        state
            .headers
            .get(&number)
            .cloned()
            .ok_or(L1Error::BlockNotFound(BlockNumberOrTag::Number(number)))
    }

    async fn account_witness(
        &self,
        address: Address,
        slots: &[B256],
        block: u64,
    ) -> Result<AccountWitness, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let delay = self.state().proof_delay;
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
        self.pause_at(block).await;
        let state =
            self.record(L1Call::AccountWitness { address, slots: slots.to_vec(), block })?;
        if let Some(err) = &state.proof_fail {
            return Err(err.clone());
        }
        if let Some((slot, err)) = &state.proof_fail_slot &&
            slots.contains(slot)
        {
            return Err(err.clone());
        }
        if let Some(proof) = &state.proof_override {
            return Ok(proof.clone());
        }
        let mut witness = Self::state_at(&state, address, block)?.witness(address, slots);
        if state.proof_tamper || state.proof_tamper_at == Some((address, block)) {
            witness.balance += U256::from(1);
        }
        Ok(witness)
    }

    async fn finalized_unzen_hash(
        &self,
        inbox: Address,
        hash: B256,
    ) -> Result<Option<B256>, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let state = self.record(L1Call::FinalizedUnzenHash { inbox, hash })?;
        Ok(state
            .unzen_finalized_hash
            .filter(|(unzen, _)| *unzen == inbox)
            .map(|(_, finalized)| finalized))
    }

    async fn call_at(&self, address: Address, input: Bytes, hash: B256) -> Result<Bytes, L1Error> {
        use alloy_sol_types::SolCall;
        let _call = InFlight::new(self);
        self.pause().await;
        let state = self.record(L1Call::CallAt { address, input: input.clone(), hash })?;
        if let Some(error) = &state.call_fail {
            return Err(error.clone());
        }
        match state.etna_fork_time {
            Some((inbox, value))
                if inbox == address && input[..] == crate::app::etnaForkTimeCall::SELECTOR[..] =>
            {
                Ok(U256::from(value).to_be_bytes::<32>().to_vec().into())
            }
            _ => state
                .call_answers
                .get(&(address, input))
                .cloned()
                .ok_or_else(|| L1Error::Rpc(format!("mock L1: no call answer from {address}"))),
        }
    }

    async fn inbox_logs(
        &self,
        inbox: Address,
        topic0: B256,
        topic1: B256,
        from: u64,
        to: u64,
    ) -> Result<Vec<Bytes>, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        let delay = self.state().log_delay;
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
        let state = self.record(L1Call::InboxLogs { inbox, topic0, topic1, from, to })?;
        if let Some(error) = &state.log_fail {
            return Err(error.clone());
        }
        let mut logs: Vec<&MockLog> = state
            .logs
            .iter()
            .filter(|log| {
                log.address == inbox &&
                    log.topics == [topic0, topic1] &&
                    (from..=to).contains(&log.block)
            })
            .collect();
        logs.sort_by_key(|log| log.block);
        Ok(logs.into_iter().map(|log| log.data.clone()).collect())
    }

    async fn storage_at(&self, address: Address, slot: B256, block: u64) -> Result<U256, L1Error> {
        let _call = InFlight::new(self);
        self.pause().await;
        self.pause_at(block).await;
        let state = self.record(L1Call::StorageAt { address, slot, block })?;
        Ok(Self::state_at(&state, address, block)?.storage(address, slot))
    }
}

/// One call made to a [`MockEngine`].
#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) enum EngineCall {
    CheckCapabilities,
    BuildBlock { parent: B256, attrs: Box<TaikoPayloadAttributes> },
    NewPayload(B256),
    Forkchoice { head: B256, safe: B256, finalized: B256 },
    HeaderByNumber(u64),
    LatestHeader,
    FinalizedHeader,
    HistoricalState(B256),
    StorageAt { address: Address, slots: Vec<B256>, hash: B256 },
    ProxyImplementation { proxy: Address, hash: B256, state_root: B256 },
}

/// The scriptable state of a [`MockEngine`]: scripted queues first, then a simple EL.
#[derive(Debug, Default)]
pub(crate) struct MockEngineState {
    /// Additional delay of each canonical-header read, independent of other EL methods.
    pub(crate) header_read_delay: Option<Duration>,
    /// Additional delay of each FCU, independent of payload import and header reads.
    pub(crate) forkchoice_delay: Option<Duration>,
    /// Explicitly configured finalized boundary, absent when unknown.
    pub(crate) finalized: Option<Header>,
    /// Hashes for which the mock retains historical state, independent of headers.
    pub(crate) historical_state: std::collections::BTreeSet<B256>,
    /// When set, every historical state probe fails with this error.
    pub(crate) historical_state_fail: Option<EngineError>,
    /// The canonical chain served by `header_by_number`.
    pub(crate) chain: BTreeMap<u64, Header>,
    /// Every block the EL holds, canonical or not, by hash.
    pub(crate) known: HashMap<B256, Header>,
    /// Blocks backfilled at once when an unscripted `forkchoice` names an unknown head.
    pub(crate) backfill: BTreeMap<u64, Header>,
    /// Each proxy's proven EIP-1967 implementation or error; unlisted proxies have none.
    pub(crate) proxy_implementations: BTreeMap<Address, Result<Address, EngineError>>,
    /// Storage words by block hash, then account and slot; unlisted slots read zero.
    pub(crate) storage: BTreeMap<B256, BTreeMap<(Address, B256), U256>>,
    /// Scripted `storage_at` answers (before falling back to `storage`).
    pub(crate) storage_script: VecDeque<Result<Vec<U256>, EngineError>>,
    /// Scripted `header_by_number` answers (before falling back to `chain`).
    pub(crate) header_script: VecDeque<Result<Option<Header>, EngineError>>,
    /// Scripted `build_block` answers (an empty queue builds [`simple_block`]).
    pub(crate) build_script: VecDeque<Result<ExecutionBlock, EngineError>>,
    /// Unscripted payloads need their parent in the known set, as on an EL without peers.
    pub(crate) require_payload_parent: bool,
    /// Scripted `new_payload` answers (before the default `Valid`).
    pub(crate) new_payload_script: VecDeque<Result<PayloadVerdict, EngineError>>,
    /// Scripted `forkchoice` answers (before the default canonicalization).
    pub(crate) forkchoice_script: VecDeque<Result<PayloadVerdict, EngineError>>,
    /// What `check_capabilities` returns.
    pub(crate) capabilities: Option<EngineError>,
    /// When set, every call first sleeps this long (tokio time).
    pub(crate) delay: Option<Duration>,
    /// Scripted per-call sleeps, popped before falling back to `delay`.
    pub(crate) delay_script: VecDeque<Duration>,
    /// Every call, in order.
    pub(crate) calls: Vec<EngineCall>,
}

/// The empty block a simple EL builds from the requested attributes.
pub(crate) fn simple_block(parent_hash: B256, attrs: &TaikoPayloadAttributes) -> ExecutionBlock {
    let eth = &attrs.payload_attributes;
    let number = attrs.l1_origin.block_id.to::<u64>();
    let header = Header {
        parent_hash,
        number,
        timestamp: eth.timestamp,
        beneficiary: eth.suggested_fee_recipient,
        extra_data: attrs.block_metadata.extra_data.clone(),
        parent_beacon_block_root: eth.parent_beacon_block_root,
        gas_limit: attrs.block_metadata.gas_limit,
        base_fee_per_gas: Some(attrs.base_fee_per_gas.to::<u64>()),
        mix_hash: eth.prev_randao,
        withdrawals_root: Some(EMPTY_ROOT_HASH),
        blob_gas_used: Some(0),
        excess_blob_gas: Some(0),
        requests_hash: Some(EMPTY_REQUESTS_HASH),
        block_access_list_hash: Some(EMPTY_BLOCK_ACCESS_LIST_HASH),
        slot_number: eth.slot_number,
        ommers_hash: EMPTY_OMMER_ROOT_HASH,
        nonce: B64::ZERO,
        state_root: keccak256(parent_hash),
        transactions_root: EMPTY_ROOT_HASH,
        receipts_root: EMPTY_ROOT_HASH,
        gas_used: 0,
        ..Header::default()
    };
    ExecutionBlock { header, transactions: vec![] }
}

impl MockEngineState {
    /// Makes the known block `head` and its known ancestors canonical, dropping blocks above.
    fn canonicalize(&mut self, head: &Header) {
        self.chain.retain(|number, _| *number <= head.number);
        let mut cursor = Some(head.clone());
        while let Some(header) = cursor {
            if self.chain.get(&header.number).is_some_and(|h| h.hash_slow() == header.hash_slow()) {
                break;
            }
            cursor = self.known.get(&header.parent_hash).cloned();
            self.chain.insert(header.number, header);
        }
    }
}

/// An in-memory execution engine with scripted answers and a simple canonical-chain model.
#[derive(Debug, Default)]
pub(crate) struct MockEngine {
    state: Mutex<MockEngineState>,
}

impl MockEngine {
    /// An engine with an empty chain.
    pub(crate) fn new() -> Self {
        Self::default()
    }

    /// An engine whose canonical chain (and known set) is `headers`.
    pub(crate) fn with_chain(headers: impl IntoIterator<Item = Header>) -> Self {
        let engine = Self::new();
        {
            let mut state = engine.state();
            for header in headers {
                state.known.insert(header.hash_slow(), header.clone());
                state.chain.insert(header.number, header);
            }
        }
        engine
    }

    /// The same EL after a restart: only its database survives.
    pub(crate) fn reopen(&self) -> Self {
        let engine = Self::new();
        {
            let old = self.state();
            let mut state = engine.state();
            state.chain = old.chain.clone();
            state.known = old.known.clone();
            state.storage = old.storage.clone();
        }
        engine
    }

    /// Sets the word at `slot` of `address` in the post-state of block `hash`.
    pub(crate) fn set_storage(&self, hash: B256, address: Address, slot: B256, value: U256) {
        self.state().storage.entry(hash).or_default().insert((address, slot), value);
    }

    /// Sets the candidate snapshot `words` of `staking` in the post-state of block `hash`.
    pub(crate) fn set_staking_words(&self, hash: B256, staking: Address, words: &StakingWords) {
        let values = [words.snapshot_height, words.total_stake]
            .into_iter()
            .chain(words.records.iter().flatten().copied());
        let mut state = self.state();
        let storage = state.storage.entry(hash).or_default();
        for (slot, value) in etna_core::staking::snapshot_slots().into_iter().zip(values) {
            storage.insert((staking, slot), value);
        }
    }

    /// Adds `header` to the known (not canonical) blocks.
    pub(crate) fn insert_known(&self, header: Header) {
        self.state().known.insert(header.hash_slow(), header);
    }

    /// Locks the state for scripting or inspection.
    pub(crate) fn state(&self) -> MutexGuard<'_, MockEngineState> {
        self.state.lock().expect("mock engine lock")
    }

    /// Every call so far, in order.
    pub(crate) fn calls(&self) -> Vec<EngineCall> {
        self.state().calls.clone()
    }

    /// Sleeps for the next `delay_script` entry or else `delay`, without holding the lock.
    async fn pause(&self) {
        let delay = {
            let mut state = self.state();
            state.delay_script.pop_front().or(state.delay)
        };
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
    }
}

#[async_trait]
impl Engine for MockEngine {
    async fn proxy_implementation(
        &self,
        proxy: Address,
        hash: B256,
        state_root: B256,
    ) -> Result<Option<Address>, EngineError> {
        let mut state = self.state();
        state.calls.push(EngineCall::ProxyImplementation { proxy, hash, state_root });
        state.proxy_implementations.get(&proxy).cloned().transpose()
    }

    async fn check_capabilities(&self) -> Result<(), EngineError> {
        self.pause().await;
        let mut state = self.state();
        state.calls.push(EngineCall::CheckCapabilities);
        state.capabilities.clone().map_or(Ok(()), Err)
    }

    /// Pops `build_script`, defaulting to [`simple_block`]; a built block becomes known.
    async fn build_block(
        &self,
        parent_hash: B256,
        attrs: TaikoPayloadAttributes,
    ) -> Result<ExecutionBlock, EngineError> {
        self.pause().await;
        let mut state = self.state();
        let built = if state.require_payload_parent && !state.known.contains_key(&parent_hash) {
            Err(EngineError::ErrorReply {
                call: "engine_forkchoiceUpdated".into(),
                code: -38100,
                message: "unknown parent execution state".into(),
            })
        } else {
            state.build_script.pop_front().unwrap_or_else(|| Ok(simple_block(parent_hash, &attrs)))
        };
        state.calls.push(EngineCall::BuildBlock { parent: parent_hash, attrs: Box::new(attrs) });
        let built = built?;
        state.known.insert(built.header.hash_slow(), built.header.clone());
        Ok(built)
    }

    /// Pops `new_payload_script`, defaulting to `Valid`; a `Valid` block becomes known.
    async fn new_payload(&self, block: &ExecutionBlock) -> Result<PayloadVerdict, EngineError> {
        self.pause().await;
        let mut state = self.state();
        let hash = block.header.hash_slow();
        state.calls.push(EngineCall::NewPayload(hash));
        let default = if state.require_payload_parent &&
            !state.known.contains_key(&block.header.parent_hash)
        {
            PayloadVerdict::Syncing
        } else {
            PayloadVerdict::Valid
        };
        let verdict = state.new_payload_script.pop_front().unwrap_or(Ok(default))?;
        if verdict == PayloadVerdict::Valid {
            state.known.insert(hash, block.header.clone());
        }
        Ok(verdict)
    }

    /// Pops `forkchoice_script`; else a known `head` becomes canonical and an unknown one answers
    /// `Syncing` and applies `backfill`.
    async fn forkchoice(
        &self,
        head: B256,
        safe: B256,
        finalized: B256,
    ) -> Result<PayloadVerdict, EngineError> {
        self.pause().await;
        let delay = self.state().forkchoice_delay;
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
        let mut state = self.state();
        state.calls.push(EngineCall::Forkchoice { head, safe, finalized });
        let known = state.known.get(&head).cloned();
        let verdict = match state.forkchoice_script.pop_front() {
            Some(scripted) => scripted?,
            None if known.is_some() => PayloadVerdict::Valid,
            None => {
                for (number, header) in std::mem::take(&mut state.backfill) {
                    state.known.insert(header.hash_slow(), header.clone());
                    state.chain.insert(number, header);
                }
                PayloadVerdict::Syncing
            }
        };
        if let (PayloadVerdict::Valid, Some(header)) = (&verdict, known) {
            state.canonicalize(&header);
        }
        Ok(verdict)
    }

    /// Reads the explicitly configured finalized boundary.
    async fn finalized_header(&self) -> Result<Option<Header>, EngineError> {
        self.pause().await;
        let mut state = self.state();
        state.calls.push(EngineCall::FinalizedHeader);
        Ok(state.finalized.clone())
    }

    /// Pops `storage_script`; else only a block in `storage` or canonical answers, like a real
    /// EL's hash-pinned canonical read.
    async fn storage_at(
        &self,
        address: Address,
        slots: &[B256],
        hash: B256,
    ) -> Result<Vec<U256>, EngineError> {
        self.pause().await;
        let mut state = self.state();
        state.calls.push(EngineCall::StorageAt { address, slots: slots.to_vec(), hash });
        if let Some(scripted) = state.storage_script.pop_front() {
            return scripted;
        }
        let words = state.storage.get(&hash);
        if words.is_none() && !state.chain.values().any(|header| header.hash_slow() == hash) {
            return Err(EngineError::Transport(format!("mock EL holds no canonical block {hash}")));
        }
        Ok(slots
            .iter()
            .map(|slot| {
                words.and_then(|words| words.get(&(address, *slot))).copied().unwrap_or_default()
            })
            .collect())
    }
}

#[async_trait]
impl ExecutionHistory for MockEngine {
    async fn historical_state_available(&self, hash: B256) -> Result<bool, EngineError> {
        self.pause().await;
        let mut state = self.state();
        state.calls.push(EngineCall::HistoricalState(hash));
        if let Some(error) = &state.historical_state_fail {
            return Err(error.clone());
        }
        Ok(state.historical_state.contains(&hash))
    }

    /// The highest block of the canonical `chain`.
    async fn latest_header(&self) -> Result<Option<Header>, EngineError> {
        self.pause().await;
        let mut state = self.state();
        state.calls.push(EngineCall::LatestHeader);
        Ok(state.chain.last_key_value().map(|(_, header)| header.clone()))
    }

    /// Pops `header_script`, falling back to the canonical `chain`.
    async fn header_by_number(&self, number: u64) -> Result<Option<Header>, EngineError> {
        self.pause().await;
        let delay = self.state().header_read_delay;
        if let Some(delay) = delay {
            tokio::time::sleep(delay).await;
        }
        let mut state = self.state();
        state.calls.push(EngineCall::HeaderByNumber(number));
        match state.header_script.pop_front() {
            Some(scripted) => scripted,
            None => Ok(state.chain.get(&number).cloned()),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{l1::mpt::verify_account_witness, test_utils::l1_header};

    #[tokio::test]
    async fn mock_l1_serves_real_proofs_and_records_calls() {
        let address = Address::repeat_byte(0xaa);
        let slot = B256::with_last_byte(1);
        let state =
            TestState::new(vec![(address, 1, U256::ZERO, B256::ZERO, vec![(slot, U256::from(9))])]);
        let l1 = MockL1::new(5);
        let header = l1.insert_block(l1_header(5, 50), state);

        let witness = l1.account_witness(address, &[slot], 5).await.unwrap();
        let verified = verify_account_witness(header.state_root(), &witness, &[slot]).unwrap();
        assert_eq!(verified.get(slot), Some(U256::from(9)));
        assert_eq!(l1.storage_at(address, slot, 5).await, Ok(U256::from(9)));
        assert!(matches!(l1.storage_at(Address::ZERO, slot, 5).await, Err(L1Error::Rpc(_))));
        assert_eq!(
            l1.account_witness(address, &[slot], 6).await,
            Err(L1Error::BlockNotFound(BlockNumberOrTag::Number(6)))
        );

        l1.state().fail = Some(L1Error::Rpc("down".into()));
        assert_eq!(l1.finalized_number().await, Err(L1Error::Rpc("down".into())));
        assert_eq!(l1.calls().len(), 5);
    }

    #[tokio::test]
    async fn mock_engine_canonicalizes_known_heads() {
        let a = Header { number: 1, ..Header::default() };
        let b1 = Header { number: 2, parent_hash: a.hash_slow(), ..Header::default() };
        let b2 =
            Header { number: 2, parent_hash: a.hash_slow(), timestamp: 1, ..Header::default() };
        let c2 = Header { number: 3, parent_hash: b2.hash_slow(), ..Header::default() };
        let engine = MockEngine::with_chain([a.clone(), b1]);
        engine.insert_known(b2.clone());
        engine.insert_known(c2.clone());

        assert_eq!(
            engine.forkchoice(B256::repeat_byte(9), B256::ZERO, B256::ZERO).await,
            Ok(PayloadVerdict::Syncing)
        );
        assert_eq!(
            engine.forkchoice(c2.hash_slow(), B256::ZERO, B256::ZERO).await,
            Ok(PayloadVerdict::Valid)
        );
        assert_eq!(engine.header_by_number(2).await, Ok(Some(b2)));
        assert_eq!(engine.header_by_number(3).await, Ok(Some(c2)));

        assert_eq!(
            engine.forkchoice(a.hash_slow(), B256::ZERO, B256::ZERO).await,
            Ok(PayloadVerdict::Valid)
        );
        assert_eq!(engine.header_by_number(2).await, Ok(None), "blocks above the head drop");
    }
}
