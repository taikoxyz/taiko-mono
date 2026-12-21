//! State sync (DATA-5.4): the four ABCI snapshot methods.
//!
//! A snapshot at a landed checkpoint s has format 1 and one chunk whose keccak256 is its hash.
//! The chunk carries only ELHash(s), the validator-state preimage after s and the generation's
//! original genesis document; the app derives the rest of its state from its own EL at s and its
//! own finalized L1. The node's EL must already hold block s as its head. Every failure answers a
//! result or halts for safety, never an ABCI error (DATA-5.4-5a).

use alloy_consensus::Header;
use alloy_primitives::{B256, Bytes, U256, keccak256};
use serde::{Deserialize, Serialize};
use tendermint::abci::{response::ApplySnapshotChunkResult, types::Snapshot};

use super::{
    AbciError, App, app_hash, check_stored_state, cometbft_height,
    finalize::{Backoff, kept_fallback_keys},
    within,
};
use crate::{
    ChainParams,
    committee::{self, SignerSource},
    engine::Engine,
    envelope::AnchorWitness,
    fallback::FallbackKeys,
    genesis::{BootstrapWitness, GenesisDoc, VerifiedGenesis, decode_bootstrap_state},
    l1::{L1Source, OwnFinality, header_at, layout::inbox, own_finality, verify_anchor_witness},
    recovery::{RecoveryBootstrap, RecoveryError, check_recovery_canonicality},
    rules::decode_extra_data_prefix,
    store::{AppState, Checkpoint, ExecutionFloor, FallbackReason, Record, SignerStatus, Signers},
    types::{AnchorState, ParentInfo},
    valstate::{self, ValState},
    wire::{request, response},
};

/// The only snapshot format.
pub const SNAPSHOT_FORMAT: u32 = 1;

/// The encoding version of a snapshot's chunk.
const CHUNK_VERSION: u32 = 1;

/// The largest chunk the app decodes: far above a preimage of 128 validators and a recovery
/// genesis document, and below CometBFT's 16 MB chunk message.
pub const MAX_CHUNK_BYTES: usize = 8 << 20;

/// The one chunk of a snapshot at s (DATA-5.4-2a), as strict JSON.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Chunk {
    /// [`CHUNK_VERSION`].
    version: u32,
    /// The snapshot height s.
    height: u64,
    /// ELHash(s).
    el_hash: B256,
    /// The exact preimage of valStateHash(s), the validator state after s.
    val_state: Bytes,
    /// The current generation's original genesis document.
    genesis: GenesisDoc,
}

/// The snapshot `OfferSnapshot` accepted, which `ApplySnapshotChunk` restores.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct Offer {
    /// The snapshot height s.
    height: u64,
    /// The snapshot's hash, the keccak256 of its chunk.
    hash: B256,
    /// The app hash after s that CometBFT's light client verified in header(s + 1).
    app_hash: B256,
}

/// A chunk that decodes strictly and gives the trusted app hash, before any check against the
/// own EL or L1.
struct Candidate {
    /// The snapshot height s.
    height: u64,
    /// ELHash(s).
    el_hash: B256,
    /// The validator state after s.
    val_state: ValState,
    /// The original genesis document.
    genesis: GenesisDoc,
    /// What the document verifies to without I/O.
    fixed: VerifiedGenesis,
    /// The bootstrap witness the document embeds.
    witness: BootstrapWitness,
}

impl<L: L1Source, E: Engine> App<L, E> {
    /// Handles `ListSnapshots`: one snapshot of each served checkpoint
    /// ([`AppState::served_snapshots`]) whose chunk this node can rebuild (DATA-5.4-8).
    pub(super) fn list_snapshots(&self) -> response::ListSnapshots {
        let Some(state) = &self.state else { return Default::default() };
        let snapshots = state
            .served_snapshots()
            .filter_map(|checkpoint| {
                let chunk = self.chunk(checkpoint)?;
                Some(Snapshot {
                    height: cometbft_height(checkpoint.height),
                    format: SNAPSHOT_FORMAT,
                    chunks: 1,
                    hash: keccak256(&chunk).to_vec().into(),
                    metadata: Default::default(),
                })
            })
            .collect();
        response::ListSnapshots { snapshots }
    }

    /// Handles `LoadSnapshotChunk`: the chunk of a listed snapshot, rebuilt on demand; empty for
    /// anything else.
    pub(super) fn load_snapshot_chunk(
        &self,
        req: request::LoadSnapshotChunk,
    ) -> response::LoadSnapshotChunk {
        let chunk = self
            .state
            .as_ref()
            .filter(|_| req.format == SNAPSHOT_FORMAT && req.chunk == 0)
            .and_then(|state| state.served_snapshots().find(|c| c.height == req.height))
            .and_then(|checkpoint| self.chunk(checkpoint));
        response::LoadSnapshotChunk { chunk: chunk.unwrap_or_default().into() }
    }

    /// The chunk of the snapshot at `checkpoint`: the validator state the store recomputes and
    /// the stored original genesis document. `None`, logged, while either is unavailable.
    fn chunk(&self, checkpoint: &Checkpoint) -> Option<Vec<u8>> {
        let height = checkpoint.height;
        let unavailable = |reason: String| {
            tracing::warn!(height, %reason, "cannot serve the state-sync snapshot");
            None
        };
        let val_state = match self.store.load_val_state(height) {
            Ok(Record::Valid(state)) => state,
            Ok(record) => return unavailable(format!("validator state: {record:?}")),
            Err(error) => return unavailable(error.to_string()),
        };
        let genesis = match self.store.load_original_genesis() {
            Ok(Some(genesis)) => genesis,
            Ok(None) => return unavailable("no original genesis document is stored".into()),
            Err(error) => return unavailable(error.to_string()),
        };
        let val_state = val_state.encode().into();
        let chunk =
            Chunk { version: CHUNK_VERSION, height, el_hash: checkpoint.hash, val_state, genesis };
        Some(serde_json::to_vec(&chunk).expect("a chunk serializes"))
    }

    /// Handles `OfferSnapshot`: accepts a snapshot of format 1 and one chunk at the height s of
    /// the own EL's head while the EL holds the state at s (DATA-5.4-4).
    ///
    /// A store that state sync already installed at s accepts s again when its app hash is the
    /// trusted one (DATA-5.4-5a); another trusted app hash at s is a safety halt.
    pub(super) async fn offer_snapshot(
        &mut self,
        req: request::OfferSnapshot,
    ) -> Result<response::OfferSnapshot, AbciError> {
        self.snapshot_offer = None;
        let Some(snapshot) = req.snapshot else { return Ok(response::OfferSnapshot::Reject) };
        if snapshot.format != SNAPSHOT_FORMAT {
            return Ok(response::OfferSnapshot::RejectFormat);
        }
        let s = snapshot.height;
        let (Ok(hash), Ok(trusted)) =
            (B256::try_from(&snapshot.hash[..]), B256::try_from(&req.app_hash[..]))
        else {
            return Ok(response::OfferSnapshot::Reject);
        };
        if snapshot.chunks != 1 || s == 0 || s > crate::UINT48_MAX {
            return Ok(response::OfferSnapshot::Reject);
        }
        if let Some(state) = &self.state {
            if !(state.at_snapshot() && state.last_height == s) {
                return Ok(response::OfferSnapshot::Reject);
            }
            let installed = B256::from_slice(app_hash(state).as_bytes());
            if installed != trusted {
                return Err(AbciError::SafetyHalt(format!(
                    "state sync at {s}: the trusted app hash {trusted} differs from the installed \
                     {installed}"
                )));
            }
        } else {
            let mut backoff = Backoff::startup("OfferSnapshot", s);
            let held = loop {
                match self.el_head_at(s).await {
                    Ok(held) => break held,
                    Err(error) => self.await_state_sync_input(&mut backoff, error).await?,
                }
            };
            if !held {
                tracing::info!(height = s, "refusing a snapshot away from the EL head");
                return Ok(response::OfferSnapshot::Reject);
            }
        }
        self.snapshot_offer = Some(Offer { height: s, hash, app_hash: trusted });
        Ok(response::OfferSnapshot::Accept)
    }

    /// Whether the own EL's canonical head is block `s` and the EL holds the state at s.
    async fn el_head_at(&self, s: u64) -> Result<bool, AbciError> {
        let limit = self.opts.engine_timeout;
        let read = |number| within("EL header read", limit, self.engine.header_by_number(number));
        let Some(header) = read(s).await? else { return Ok(false) };
        if read(s + 1).await?.is_some() {
            return Ok(false);
        }
        let state = self.engine.historical_state_available(header.hash_slow());
        within("EL state read", limit, state).await
    }

    /// Handles `ApplySnapshotChunk` for the accepted offer.
    ///
    /// A chunk that does not hash to the snapshot is fetched again and its sender rejected; a
    /// candidate that fails decoding, the trusted app hash or its genesis check is rejected.
    /// Missing material waits inside the call; contradictory authenticated data halts. Success
    /// installs the derived state as an ordinary store with `execution_floor` s.
    pub(super) async fn apply_snapshot_chunk(
        &mut self,
        req: request::ApplySnapshotChunk,
    ) -> Result<response::ApplySnapshotChunk, AbciError> {
        let Some(offer) = self.snapshot_offer.filter(|_| req.index == 0) else {
            return Ok(applied(ApplySnapshotChunkResult::RejectSnapshot));
        };
        if keccak256(&req.chunk) != offer.hash {
            tracing::warn!(height = offer.height, sender = %req.sender, "refetching a state-sync chunk that does not hash to its snapshot");
            return Ok(response::ApplySnapshotChunk {
                result: ApplySnapshotChunkResult::Retry,
                refetch_chunks: vec![0],
                reject_senders: Some(req.sender)
                    .filter(|sender| !sender.is_empty())
                    .into_iter()
                    .collect(),
            });
        }
        self.snapshot_offer = None;
        // OfferSnapshot matched an installed store's app hash: nothing is left to restore.
        if self.state.is_some() {
            return Ok(applied(ApplySnapshotChunkResult::Accept));
        }
        let candidate = match decode_candidate(&req.chunk, &offer, &self.params) {
            Ok(candidate) => candidate,
            Err(reason) => {
                tracing::warn!(height = offer.height, %reason, "rejecting a state-sync snapshot");
                return Ok(applied(ApplySnapshotChunkResult::RejectSnapshot));
            }
        };
        let epoch = self.connections.current();
        let mut backoff = Backoff::startup("ApplySnapshotChunk", offer.height);
        let restored = loop {
            match self.restore(&candidate).await {
                Ok(restored) => break restored,
                Err(error) => self.await_state_sync_input(&mut backoff, error).await?,
            }
        };
        let (state, bootstrap) = match restored {
            Ok(restored) => restored,
            Err(reason) => {
                tracing::warn!(height = offer.height, %reason, "rejecting a state-sync snapshot");
                return Ok(applied(ApplySnapshotChunkResult::RejectSnapshot));
            }
        };
        self.store.save_original_genesis(&candidate.genesis)?;
        self.store.install_snapshot(&state, bootstrap.as_ref())?;
        let report = super::AppHashReport::of(&state);
        tracing::info!(%report, "state sync installed the app state");
        self.state = Some(state);
        self.el_reconciled_epoch = Some(epoch);
        self.publish_state_metrics();
        self.trust.committed(self.state.as_ref().expect("installed state"));
        Ok(applied(ApplySnapshotChunkResult::Accept))
    }

    /// One attempt to derive the state after s from `c`, the own EL and the own finalized L1
    /// (DATA-5.4-2a), and the recovery sidecar to install with it. `Ok(Err(reason))` rejects
    /// the candidate.
    async fn restore(
        &self,
        c: &Candidate,
    ) -> Result<Result<(AppState, Option<RecoveryBootstrap>), String>, AbciError> {
        let s = c.height;
        self.check_execution_floor(ExecutionFloor { number: s, hash: c.el_hash }).await?;
        let header = self.el_header(s).await?;
        let extra = decode_extra_data_prefix(&header.extra_data).map_err(|error| {
            AbciError::SafetyHalt(format!(
                "state sync: block {s} carries no Etna extraData: {error}"
            ))
        })?;
        let generation = c.fixed.recovery.as_ref().map_or(0, |recovery| recovery.generation);
        if extra.generation != generation {
            return Ok(Err(format!(
                "the genesis document is of generation {generation}, block {s} of {}",
                extra.generation
            )));
        }
        if let Err(reason) = self.check_genesis_on_own_l1(&c.fixed, &c.witness).await? {
            return Ok(Err(reason));
        }
        let limit = self.opts.l1_timeout;
        let anchor = self.own_anchor(extra.anchor).await?;
        if header.parent_beacon_block_root != Some(anchor.state_root) ||
            anchor.inbox.recovery_generation != generation
        {
            return Err(AbciError::SafetyHalt(format!(
                "state sync: block {s} contradicts its own-L1 anchor {}",
                extra.anchor
            )));
        }
        let finalized = within("L1 finalized read", limit, self.l1.finalized_number()).await?;
        let current = self.own_anchor(finalized).await?.inbox.recovery_generation;
        if current != generation {
            return Err(AbciError::SafetyHalt(format!(
                "state sync: block {s} is of generation {generation}, the own finalized Inbox's is \
                 {current}"
            )));
        }
        let bootstrap = match &c.witness {
            BootstrapWitness::Recovery(w) => Some(self.recovery_history(w).await?.0),
            BootstrapWitness::Initial(_) => None,
        };
        let below = self.el_header(s - 1).await?;
        let base_fee = header.base_fee_per_gas.filter(|_| below.hash_slow() == header.parent_hash);
        let Some(base_fee) = base_fee else {
            return Err(AbciError::SafetyHalt(format!(
                "state sync: the own EL's block {s} has no base fee or another parent than its \
                 block {}",
                s - 1
            )));
        };
        let parent = ParentInfo {
            number: s,
            hash: c.el_hash,
            timestamp: header.timestamp,
            gas_limit: header.gas_limit,
            gas_used: header.gas_used,
            base_fee,
            difficulty: header.difficulty,
            grandparent_timestamp: below.timestamp,
        };
        let mut state = c.fixed.start_state(c.genesis.chain_id.clone(), parent, anchor)?;
        state.last_height = s;
        state.val_state = c.val_state.clone();
        state.execution_floor = Some(ExecutionFloor { number: s, hash: c.el_hash });
        state.snapshot_checkpoints = vec![Checkpoint { height: s, hash: c.el_hash }];
        let (set, after, anchored) = self.decide_signers(&state, s).await?;
        if !committee::validator_updates(&state.val_state.next.members(), &set.members).is_empty() {
            return Err(AbciError::SafetyHalt(format!(
                "state sync: the validator state after {s} holds another set for {} than the one \
                 derived from the EL state at {s} and its anchor",
                s + 2
            )));
        }
        let next = self.synced_next_signers(&c.fixed, &state, &below).await?;
        state.fallback_keys = kept_fallback_keys(&state, anchored);
        state.signers = Signers { next, after };
        check_stored_state(&state, &self.params)?;
        Ok(Ok((state, bootstrap)))
    }

    /// Checks the L1 evidence of a verified genesis document against the own finalized L1: its
    /// L1 headers final and canonical there and, for a recovery, its generation record and c's
    /// landing still current. `Ok(Err(reason))` when the own L1 contradicts it; an L1 block that
    /// is not final yet is missing data.
    pub(super) async fn check_genesis_on_own_l1(
        &self,
        fixed: &VerifiedGenesis,
        witness: &BootstrapWitness,
    ) -> Result<Result<(), String>, AbciError> {
        let limit = self.opts.l1_timeout;
        match witness {
            BootstrapWitness::Initial(_) => {
                for header in &fixed.l1_headers {
                    let (number, hash) = (header.number(), header.hash());
                    let finality = own_finality(self.l1(), number, hash);
                    match within("genesis header finality", limit, finality).await? {
                        OwnFinality::Canonical => {}
                        OwnFinality::NotFinal { .. } => {
                            return Err(AbciError::GenesisNotFinal { number, hash });
                        }
                        OwnFinality::OffChain { .. } => {
                            return Ok(Err(format!(
                                "genesis L1 block {number} is not on the own L1"
                            )));
                        }
                    }
                }
            }
            BootstrapWitness::Recovery(w) => {
                let check = check_recovery_canonicality(self.l1(), &self.params, w);
                match within("recovery evidence check", limit, async {
                    Ok::<_, AbciError>(check.await)
                })
                .await?
                {
                    Ok(()) => {}
                    Err(RecoveryError::Invalid(reason)) => {
                        return Ok(Err(format!(
                            "the recovery evidence fails on the own L1: {reason}"
                        )));
                    }
                    Err(error) => return Err(error.into()),
                }
            }
        }
        Ok(Ok(()))
    }

    /// Where the set that signs s + 1, `state`'s current set, comes from, from the anchor of
    /// s − 1 that decided it. Without the post-state of s − 1 a set equal to that anchor's
    /// fallback key list is reported as the list ([`FallbackReason::StateSynced`]).
    async fn synced_next_signers(
        &self,
        fixed: &VerifiedGenesis,
        state: &AppState,
        below: &Header,
    ) -> Result<SignerStatus, AbciError> {
        let s = state.last_height;
        if s - 1 == fixed.start_height() {
            return Ok(SignerStatus::start(&fixed.fallback_keys));
        }
        let number = decode_extra_data_prefix(&below.extra_data)
            .map_err(|error| {
                AbciError::SafetyHalt(format!(
                    "state sync: block {} carries no Etna extraData: {error}",
                    s - 1
                ))
            })?
            .anchor;
        let anchor = if number == state.anchor.number {
            state.anchor.clone()
        } else {
            self.own_anchor(number).await?
        };
        let (hash, min_total_stake) =
            (anchor.inbox.fallback_keys_hash, anchor.inbox.min_total_stake);
        let members = state.val_state.current.members();
        let mut keys: Vec<_> = members.iter().map(|(key, _)| *key).collect();
        keys.sort();
        let list = members
            .iter()
            .all(|(_, power)| *power == 1)
            .then(|| FallbackKeys::new(keys).ok())
            .flatten()
            .filter(|keys| keys.hash() == hash);
        Ok(match list {
            Some(keys) => SignerStatus {
                fallback_reason: Some(if min_total_stake == U256::MAX {
                    FallbackReason::MinTotalStakeMax
                } else {
                    FallbackReason::StateSynced
                }),
                min_total_stake: Some(min_total_stake),
                ..SignerStatus::start(&keys)
            },
            None => SignerStatus {
                source: SignerSource::Candidate,
                fallback_reason: None,
                snapshot_height: Some(s - 1),
                total_stake: None,
                min_total_stake: Some(min_total_stake),
                fallback_keys_hash: None,
                size: members.len(),
            },
        })
    }

    /// The anchor at own-L1 block `number`: its header and the Inbox facts proven at it. A block
    /// above the own finalized one waits; a proof that fails against the own header halts.
    pub(super) async fn own_anchor(&self, number: u64) -> Result<AnchorState, AbciError> {
        let limit = self.opts.l1_timeout;
        let l1_header = within("L1 header read", limit, header_at(self.l1(), number)).await?;
        let finality = own_finality(self.l1(), number, l1_header.hash());
        match within("L1 finality", limit, finality).await? {
            OwnFinality::Canonical => {}
            OwnFinality::NotFinal { finalized } => {
                return Err(AbciError::StateSyncPending(format!(
                    "L1 block {number} is above the own finalized {finalized}"
                )));
            }
            OwnFinality::OffChain { .. } => {
                return Err(AbciError::SafetyHalt(format!(
                    "state sync: the own L1 changed its block {number} while it was read"
                )));
            }
        }
        let slots = inbox::anchor_slots();
        let proof = self.l1.account_witness(self.params.inbox, &slots, number);
        let inbox = within("Inbox proof read", limit, proof).await?;
        verify_anchor_witness(&AnchorWitness { l1_header, inbox }, self.params.inbox).map_err(
            |error| {
                AbciError::SafetyHalt(format!(
                    "state sync: the own L1's Inbox proof at {number} fails: {error}"
                ))
            },
        )
    }

    /// Waits out missing data of a snapshot method; any other failure is a safety halt.
    async fn await_state_sync_input(
        &self,
        backoff: &mut Backoff,
        error: AbciError,
    ) -> Result<(), AbciError> {
        self.await_startup_input(backoff, "state sync", error).await.map_err(halt)
    }
}

/// `error` as a safety halt: a snapshot method answers a result or halts, never an ABCI error.
pub(super) fn halt(error: AbciError) -> AbciError {
    match error {
        halt @ AbciError::SafetyHalt(_) => halt,
        error => AbciError::SafetyHalt(format!("state sync: {error}")),
    }
}

/// An `ApplySnapshotChunk` answer of `result` alone.
fn applied(result: ApplySnapshotChunkResult) -> response::ApplySnapshotChunk {
    response::ApplySnapshotChunk { result, refetch_chunks: vec![], reject_senders: vec![] }
}

/// The candidate in `bytes` for `offer`, checked without I/O; the reason to reject it otherwise.
fn decode_candidate(
    bytes: &[u8],
    offer: &Offer,
    params: &ChainParams,
) -> Result<Candidate, String> {
    if bytes.len() > MAX_CHUNK_BYTES {
        return Err(format!("the chunk has {} bytes, above {MAX_CHUNK_BYTES}", bytes.len()));
    }
    let chunk: Chunk = serde_json::from_slice(bytes)
        .map_err(|error| format!("the chunk does not decode: {error}"))?;
    if chunk.version != CHUNK_VERSION || chunk.height != offer.height {
        return Err(format!("the chunk is version {} at height {}", chunk.version, chunk.height));
    }
    let val_state = ValState::decode(&chunk.val_state)
        .map_err(|error| format!("the validator state does not decode: {error}"))?;
    if val_state.height != offer.height {
        return Err(format!("the validator state is the one after {}", val_state.height));
    }
    if valstate::app_hash(chunk.el_hash, val_state.hash()) != offer.app_hash {
        return Err("ELHash(s) and the validator state do not give the trusted app hash".into());
    }
    let (fixed, witness) = verified_genesis(&chunk.genesis, params)
        .map_err(|error| format!("the genesis document fails: {error}"))?;
    if offer.height <= fixed.start_height() {
        return Err("the snapshot is not above the generation's start".into());
    }
    Ok(Candidate {
        height: offer.height,
        el_hash: chunk.el_hash,
        val_state,
        genesis: chunk.genesis,
        fixed,
        witness,
    })
}

/// What the original genesis document `doc` verifies to without I/O, and the bootstrap witness it
/// embeds.
pub(super) fn verified_genesis(
    doc: &GenesisDoc,
    params: &ChainParams,
) -> Result<(VerifiedGenesis, BootstrapWitness), crate::GenesisError> {
    let fixed = crate::genesis::verify_original_genesis(doc, params)?;
    let app_state = serde_json::to_vec(&doc.app_state).expect("the app state serializes");
    let witness = decode_bootstrap_state(&app_state).expect("a verified genesis document decodes");
    Ok((fixed, witness))
}
