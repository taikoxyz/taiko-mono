//! Deterministic block validation shared by `ProcessProposal`, `FinalizeBlock` and the lander:
//! every check except the node-local ones, marked ¹ here, which affect liveness only.
//! [`validate_block`] reads no L1 and no EL, only a [`ChainContext`].

use std::fmt;

use alloy_consensus::Header;
use alloy_primitives::B256;
use protocol::shasta::constants::min_base_fee_for_chain;

use crate::{
    config::ChainParams,
    engine::EngineError,
    envelope::{AnchorWitness, EnvelopeError, EtnaEnvelope, ExecutionBlock},
    forced::{self, ForcedContext, ForcedDecision, ForcedError},
    l1::{L1Error, WitnessError, verify_anchor_witness},
    rules::{self, ExpectedHeader, GenerationCheck, HeaderInputs, RuleViolation},
    store::AppState,
    types::{AnchorState, GenerationTiming, GenesisRecord, ParentInfo},
    valstate::ValEntry,
};

/// The committed chain a block is validated on top of, filled by the app or the lander.
#[derive(Clone, Copy)]
pub struct ChainContext<'a> {
    /// The genesis record: the Etna start and `L1_0`.
    pub genesis: &'a GenesisRecord,
    /// The generation's forced inclusion delay `D` and `maxAnchorAge`.
    pub timing: GenerationTiming,
    /// The chain's recovery generation.
    pub generation: u64,
    /// Fixed authenticated generation origin; absent for generation zero.
    pub recovery: Option<&'a crate::recovery::RecoveryOrigin>,
    /// The committed parent block; the block must be at `parent.number + 1`.
    pub parent: &'a ParentInfo,
    /// The parent's anchor and the Inbox facts proven at it.
    pub anchor: &'a AnchorState,
    /// The forced inclusion cursor after the parent.
    pub forced_cursor: u64,
    /// The set that signs this block, in CometBFT order.
    pub signers: &'a [ValEntry],
    /// The set that signs the parent (the LastCommit's), in CometBFT order; empty at a
    /// generation's first block.
    pub parent_signers: &'a [ValEntry],
}

impl ChainContext<'_> {
    /// Global boundary preceding this generation's first consensus block.
    pub fn origin_height(&self) -> u64 {
        self.recovery.map_or(self.genesis.genesis_height, |origin| origin.height)
    }

    /// Earliest L1 anchor allowed in this generation.
    pub fn anchor_floor(&self) -> u64 {
        self.recovery.map_or(self.genesis.l1_0, |origin| origin.l1_number)
    }
}

impl AppState {
    /// The committed chain the next block extends, for [`validate_block`].
    pub fn chain_context(&self) -> ChainContext<'_> {
        ChainContext {
            genesis: &self.genesis,
            timing: self.timing,
            generation: self.generation,
            recovery: self.recovery.as_ref(),
            parent: &self.parent,
            anchor: &self.anchor,
            forced_cursor: self.forced_cursor,
            signers: &self.val_state.current.entries,
            parent_signers: &self.parent_signers,
        }
    }
}

/// A block that passed [`validate_block`], with everything `FinalizeBlock` needs to commit it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Validated {
    /// Hash of canonical envelope bytes, binding every witness and transaction.
    pub envelope_hash: B256,
    /// Original proposer authenticated by the candidate CometBFT block header.
    pub proposer: tendermint::account::Id,
    /// Committed cursor against which this completed decision was evaluated.
    pub parent_cursor: u64,
    /// The execution block the envelope carries.
    pub block: ExecutionBlock,
    /// The block's anchor: proven by its witness, or the parent's when it carries none.
    pub anchor: AnchorState,
    /// Pure authenticated decision, awaiting the shared singleton check if required.
    pub decision: ForcedDecision,
    /// Consensus-derived attributes reused by the asynchronous forced checker.
    pub expected: ExpectedHeader,
    /// Completed consumed index, populated only after the shared check succeeds.
    pub forced: Option<u64>,
    /// Whether the EL already executed the block and answered `VALID`.
    pub executed: bool,
}

/// Which optional witness of an envelope a [`Rejection`] concerns.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WitnessKind {
    /// The L1 anchor witness.
    Anchor,
}

impl fmt::Display for WitnessKind {
    /// `anchor`.
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str(match self {
            Self::Anchor => "anchor",
        })
    }
}

/// Why a proposal is rejected (`ProcessProposal`) or not built (`PrepareProposal`).
///
/// Most are liveness matters. [`Rejection::AnchorOffChain`] and the rejections
/// [`Rejection::requires_dependency_repair`] names are safety halts. ¹ marks node-local variants.
#[derive(Debug, thiserror::Error, PartialEq, Eq)]
pub enum Rejection {
    /// The block's transactions are not exactly one well-formed envelope.
    #[error("malformed envelope: {0}")]
    Envelope(#[from] EnvelopeError),
    /// `ProcessProposal`: a placeholder proposal with no transaction (RECOV-8-10).
    #[error("placeholder proposal: the proposer built no block")]
    PlaceholderProposal,
    /// A header field or a consensus predicate fails ([`RuleViolation`]).
    #[error(transparent)]
    Rule(#[from] RuleViolation),
    /// The anchor witness does not verify.
    #[error("anchor witness rejected: {0}")]
    Witness(#[from] WitnessError),
    /// An Inbox proof fetched from the own L1 failed authentication, unlike a peer witness.
    #[error("own L1 anchor proof rejected: {0}")]
    OwnWitness(#[source] WitnessError),
    /// The Inbox records a later recovery generation than the chain's: the chain is superseded.
    #[error("inbox recoveryGeneration {inbox} supersedes the chain generation {chain}")]
    Superseded {
        /// The running chain's generation.
        chain: u64,
        /// The Inbox's `recoveryGeneration` proven at the anchor.
        inbox: u64,
    },
    /// An earlier proposal proved a later recovery generation, so every proposal is refused.
    #[error("the chain is superseded by a later recovery generation")]
    ChainSuperseded,
    /// A witness the height requires is absent.
    #[error("the block lacks its required {0} witness")]
    MissingWitness(WitnessKind),
    /// A witness the height must not carry is present.
    #[error("the block carries an unexpected {0} witness")]
    UnexpectedWitness(WitnessKind),
    /// The certified proposer is outside the set that signs the block.
    #[error("unknown certified proposer {0}")]
    ProposerUnknown(tendermint::account::Id),
    /// ¹ The anchor L1 header is not final and canonical in the own L1 view.
    #[error("anchor L1 block {number} is not final and canonical in the own L1 view")]
    AnchorNotFinal {
        /// The anchor's L1 block number.
        number: u64,
    },
    /// `FinalizeBlock`: the anchor L1 header cannot be on the own L1 chain. A safety halt.
    #[error("anchor L1 block {number} ({hash}) is not on the own L1 chain: {detail}")]
    AnchorOffChain {
        /// The anchor's L1 block number.
        number: u64,
        /// The anchor header's hash.
        hash: B256,
        /// Why: the own L1's block at that number, or the impossible number or timestamp.
        detail: String,
    },
    /// ¹ An own-L1 read failed.
    #[error(transparent)]
    L1(#[from] L1Error),
    /// ¹ An Engine API call failed.
    #[error(transparent)]
    Engine(#[from] EngineError),
    /// The EL executed the block and answered `INVALID` with this reason.
    #[error("execution engine rejected the block: {0}")]
    PayloadInvalid(String),
    /// ¹ The EL cannot execute the block yet (`SYNCING`/`ACCEPTED`).
    #[error("execution engine is syncing")]
    PayloadSyncing,
    /// ¹ The local EL lacks the committed block the anchor's `lastCheckpoint` names.
    #[error("execution engine has no canonical block at committed height {0}")]
    LocalBlockMissing(u64),
    /// ¹ An external call exceeded its deadline.
    #[error("{0} timed out")]
    Timeout(&'static str),
    /// ¹ The fallback key list the anchor proves cannot be read from the own L1 yet; retried.
    #[error("fallback key list {0} cannot be obtained from the own L1 yet")]
    FallbackKeysUnavailable(B256),
    /// ¹ The own EL cannot serve the parent's key-to-seat words in time; retried. A malformed
    /// reply is [`Rejection::Engine`] instead.
    #[error("execution state unavailable: {0}")]
    ElState(String),
    /// `PrepareProposal`: the envelope exceeds CometBFT's `max_tx_bytes`.
    #[error("envelope of {len} bytes exceeds max_tx_bytes {max}")]
    Oversize {
        /// The encoded envelope length, in bytes.
        len: usize,
        /// The request's `max_tx_bytes`.
        max: i64,
    },
    /// `PrepareProposal`: the EL built a header that breaks the derived fields.
    #[error("built block breaks the derived header: {0}")]
    BuiltHeader(RuleViolation),
    /// The block breaks the forced inclusion rule ([`forced::check`]).
    #[error("forced inclusion rule violated: {0}")]
    Forced(#[from] ForcedError),
    /// A canonical skip failed the shared singleton check.
    #[error("forced inclusion check failed: {0}")]
    ForcedBuild(#[from] crate::engine::forced::ForcedBuildError),
    /// The raw execution block exceeds the block size bound (CONS-3.4-13).
    #[error("execution block needs {bytes} RLP bytes, above the {max}-byte block size bound")]
    BlockSizeBound {
        /// Canonical execution block RLP length, in bytes.
        bytes: usize,
        /// The block size bound, in bytes.
        max: usize,
    },
    /// The LastCommit disagrees with the replica's parent signers; needs repair.
    #[error("the LastCommit contradicts the validator-state replica: {0}")]
    LastCommit(#[from] super::last_commit::LastCommitError),
}

impl Rejection {
    /// Whether an own-node integrity failure or unavailable execution state requires repair.
    pub(crate) fn requires_dependency_repair(&self) -> bool {
        match self {
            Self::OwnWitness(_) | Self::LastCommit(_) => true,
            Self::L1(error) => error.is_integrity_failure(),
            Self::Engine(error) |
            Self::ForcedBuild(crate::engine::forced::ForcedBuildError::Engine(error)) => {
                error.is_integrity_failure() ||
                    matches!(error, EngineError::ErrorReply { code: -38100, .. })
            }
            _ => false,
        }
    }

    /// Whether a transient dependency keeps `ProcessProposal` pending instead of rejecting. An
    /// unsupported L1 header format rejects so Comet can rotate rounds.
    pub(crate) fn retryable_dependency(&self) -> bool {
        match self {
            Self::Engine(error) => error.is_retryable(),
            Self::ForcedBuild(crate::engine::forced::ForcedBuildError::Engine(error)) => {
                error.is_retryable_build()
            }
            Self::L1(error) => {
                !error.is_integrity_failure() &&
                    !matches!(error, L1Error::UnsupportedHeaderFormat { .. })
            }
            Self::Timeout(_) |
            Self::PayloadSyncing |
            Self::LocalBlockMissing(_) |
            Self::FallbackKeysUnavailable(_) |
            Self::ElState(_) => true,
            _ => false,
        }
    }

    /// A stable snake_case label for `/status` and the rejection metric.
    pub fn label(&self) -> &'static str {
        match self {
            Self::Envelope(_) => "envelope",
            Self::PlaceholderProposal => "placeholder_proposal",
            Self::Rule(rule) => rule.label(),
            Self::Witness(_) => "anchor_witness",
            Self::OwnWitness(_) => "own_l1_witness",
            Self::Superseded { .. } | Self::ChainSuperseded => "superseded",
            Self::MissingWitness(WitnessKind::Anchor) => "missing_anchor_witness",
            Self::UnexpectedWitness(WitnessKind::Anchor) => "unexpected_anchor_witness",
            Self::ProposerUnknown(_) => "proposer_unknown",
            Self::AnchorNotFinal { .. } => "anchor_not_final",
            Self::AnchorOffChain { .. } => "anchor_off_chain",
            Self::L1(_) => "l1_error",
            Self::Engine(_) => "engine_error",
            Self::PayloadInvalid(_) => "payload_invalid",
            Self::PayloadSyncing => "payload_syncing",
            Self::LocalBlockMissing(_) => "local_block_missing",
            Self::Timeout(_) => "timeout",
            Self::FallbackKeysUnavailable(_) => "fallback_keys_unavailable",
            Self::ElState(_) => "el_state_unavailable",
            Self::Oversize { .. } => "envelope_too_large",
            Self::BuiltHeader(_) => "built_header_mismatch",
            Self::Forced(_) => "forced_inclusion",
            Self::ForcedBuild(_) => "forced_skip_invalid",
            Self::BlockSizeBound { .. } => "block_size_bound",
            Self::LastCommit(_) => "last_commit",
        }
    }

    /// Whether to log at ERROR: a local build fault or a checkpoint conflict. Others log at WARN.
    pub fn logs_at_error(&self) -> bool {
        matches!(self, Self::Oversize { .. } | Self::BuiltHeader(_)) ||
            self.is_checkpoint_conflict()
    }

    /// Whether the anchor's proven `lastCheckpoint` contradicts the local chain
    /// ([`RuleViolation::is_checkpoint_conflict`]).
    pub fn is_checkpoint_conflict(&self) -> bool {
        matches!(self, Self::Rule(rule) if rule.is_checkpoint_conflict())
    }
}

/// A candidate's anchor witness and `extraData` claims, for [`check_candidate`].
#[derive(Clone, Copy, Debug)]
pub(crate) struct Candidate<'a> {
    /// The anchor witness, if the candidate carries one.
    pub(crate) anchor: Option<&'a AnchorWitness>,
    /// The generation in the candidate's `extraData`.
    pub(crate) extra_generation: u64,
    /// The anchor L1 block number in the candidate's `extraData`.
    pub(crate) extra_anchor: u64,
}

/// Validates `env` as the block at `height` on top of `chain` (every check but the ¹ ones).
/// `bft_secs` is BFT time in whole seconds. A caller that reads staking or EL state for
/// `miss_bitmap` runs [`select_block_rules`] first, so an unknown ruleset stops before the read.
pub fn validate_block(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    env: &EtnaEnvelope,
    height: u64,
    bft_secs: u64,
    proposer: tendermint::account::Id,
    miss_bitmap: u128,
) -> Result<Validated, Rejection> {
    let anchor = select_block_rules(chain, params, env, height, bft_secs)?;
    validate_selected_block(chain, params, env, height, bft_secs, proposer, miss_bitmap, anchor)
}

/// The checks of [`validate_block`] up to ruleset selection, reading no staking or EL state:
/// size, steps (a)–(h). Returns the block's anchor (proven, or inherited from the parent).
pub fn select_block_rules(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    env: &EtnaEnvelope,
    height: u64,
    bft_secs: u64,
) -> Result<AnchorState, Rejection> {
    check_execution_size(&env.block)?;
    let header = &env.block.header;
    if chain.parent.number.checked_add(1) != Some(height) {
        return Err(RuleViolation::HeightMismatch { height, parent: chain.parent.number }.into());
    }
    check_link(header, height, chain.parent.hash)?;

    // Only the extraData prefix is read before ruleset selection: later rulesets may change
    // the rest, and an unknown ruleset must wait for an upgrade, not fail ruleset 0's layout.
    let prefix = rules::decode_extra_data_prefix(&header.extra_data)?;
    check_candidate(
        chain,
        params,
        height,
        bft_secs,
        &Candidate {
            anchor: env.anchor.as_ref(),
            extra_generation: prefix.generation,
            extra_anchor: prefix.anchor,
        },
    )
}

/// The ruleset 0 checks of [`validate_block`] after [`select_block_rules`]: `extraData` and
/// its `missBitmap`, (i) proposer and derived header, (j) the forced inclusion rule.
#[allow(clippy::too_many_arguments)]
pub fn validate_selected_block(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    env: &EtnaEnvelope,
    height: u64,
    bft_secs: u64,
    proposer: tendermint::account::Id,
    miss_bitmap: u128,
    anchor: AnchorState,
) -> Result<Validated, Rejection> {
    let header = &env.block.header;
    let extra = rules::decode_extra_data(&header.extra_data)?;
    if extra.miss_bitmap != miss_bitmap {
        return Err(
            RuleViolation::MissBitmap { expected: miss_bitmap, got: extra.miss_bitmap }.into()
        );
    }

    let mut expected =
        expected_header(chain, params, height, &anchor, bft_secs, proposer, miss_bitmap)?;
    expected.beneficiary = header.beneficiary;
    rules::check_anchor_freshness(
        expected.timestamp,
        anchor.timestamp,
        chain.timing.max_anchor_age,
    )?;
    rules::check_header(header, &expected)?;
    let decision = forced::check(
        ForcedContext {
            cursor: chain.forced_cursor,
            anchor: &anchor,
            delay: chain.timing.forced_inclusion_delay,
            inbox: params.inbox,
            l2_chain_id: params.l2_chain_id,
            block_gas_limit: params.block_gas_limit,
        },
        env.forced.as_ref(),
        env.block.transactions.first().map(|tx| tx.as_ref()),
    )?;
    Ok(Validated {
        envelope_hash: alloy_primitives::keccak256(env.encode()),
        proposer,
        parent_cursor: chain.forced_cursor,
        block: env.block.clone(),
        anchor,
        decision,
        expected,
        forced: None,
        executed: false,
    })
}

/// The derived header fields of the block at `height`, after checking the proposer is a signer.
pub(crate) fn expected_header(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    height: u64,
    anchor: &AnchorState,
    bft_secs: u64,
    proposer: tendermint::account::Id,
    miss_bitmap: u128,
) -> Result<ExpectedHeader, Rejection> {
    if !rules::is_validator(chain.signers, proposer) {
        return Err(Rejection::ProposerUnknown(proposer));
    }
    rules::expected_header(&HeaderInputs {
        height,
        parent: chain.parent,
        anchor,
        bft_time_secs: bft_secs,
        generation: chain.generation,
        miss_bitmap,
        params,
        min_base_fee: min_base_fee_for_chain(params.l2_chain_id),
        beneficiary: params.fee_recipient,
    })
    .map_err(Into::into)
}

/// Steps (b)–(h): [`check_candidate_anchor`], then the rules schedule. Returns the anchor.
fn check_candidate(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    height: u64,
    bft_secs: u64,
    c: &Candidate<'_>,
) -> Result<AnchorState, Rejection> {
    let anchor = check_candidate_anchor(chain, params, height, c)?;
    rules::check_rules_schedule(
        anchor.inbox.rules_schedule,
        chain.parent,
        rules::block_timestamp(chain.parent.timestamp, bft_secs, anchor.timestamp),
    )?;
    Ok(anchor)
}

/// Authenticates or inherits the anchor, then checks progress, generation and back pressure.
pub(crate) fn check_candidate_anchor(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    height: u64,
    c: &Candidate<'_>,
) -> Result<AnchorState, Rejection> {
    let anchor = candidate_anchor(chain, params, height, c)?;
    rules::check_anchor_progress(chain.anchor.number, anchor.number, chain.anchor_floor())?;

    let inbox_generation = anchor.inbox.recovery_generation;
    if rules::check_generation(chain.generation, c.extra_generation, inbox_generation)? ==
        GenerationCheck::Superseded
    {
        return Err(Rejection::Superseded { chain: chain.generation, inbox: inbox_generation });
    }
    rules::check_back_pressure(
        height,
        anchor.inbox.last_checkpoint_height,
        params.unsettled_limit,
    )?;
    Ok(anchor)
}

/// Step (a): the header's number is `height` and its parent hash is the committed `parent`.
fn check_link(header: &Header, height: u64, parent: B256) -> Result<(), RuleViolation> {
    if header.number != height {
        return Err(RuleViolation::header_field("number", &height, &header.number));
    }
    if header.parent_hash != parent {
        return Err(RuleViolation::header_field("parent_hash", &parent, &header.parent_hash));
    }
    Ok(())
}

/// Step (b): the candidate's anchor, proven by its witness or inherited from the parent.
fn candidate_anchor(
    chain: &ChainContext<'_>,
    params: &ChainParams,
    height: u64,
    c: &Candidate<'_>,
) -> Result<AnchorState, Rejection> {
    let forced = chain.origin_height().checked_add(1) == Some(height);
    match c.anchor {
        None if forced || c.extra_anchor != chain.anchor.number => {
            Err(Rejection::MissingWitness(WitnessKind::Anchor))
        }
        None => Ok(chain.anchor.clone()),
        Some(w) if !forced && w.l1_header.number() == chain.anchor.number => {
            Err(Rejection::UnexpectedWitness(WitnessKind::Anchor))
        }
        Some(w) => Ok(verify_anchor_witness(w, params.inbox)?),
    }
}

/// Rejects raw execution blocks above the block size bound (CONS-3.4-13).
pub fn check_execution_size(block: &crate::ExecutionBlock) -> Result<(), Rejection> {
    use alloy_rlp::Encodable;
    let bytes = block.length();
    if bytes > 124_000 {
        return Err(Rejection::BlockSizeBound { bytes, max: 124_000 });
    }
    Ok(())
}

#[cfg(test)]
mod v1_size_tests {
    use super::*;
    use alloy_primitives::Bytes;
    use alloy_rlp::Encodable;
    #[test]
    fn v1_raw_block_limit_rejects_compressible_overflow() {
        let mut block = crate::ExecutionBlock {
            header: Default::default(),
            transactions: vec![Bytes::from(vec![0; 123400])],
        };
        while block.length() < 124000 {
            block.transactions[0] = Bytes::from(vec![0; block.transactions[0].len() + 1]);
        }
        assert_eq!(block.length(), 124000);
        assert!(check_execution_size(&block).is_ok());
        block.transactions[0] = Bytes::from(vec![0; block.transactions[0].len() + 1]);
        assert_eq!(block.length(), 124001);
        assert!(check_execution_size(&block).is_err());
    }

    /// RLP header length for a payload of `len` bytes.
    fn rlp_header_len(len: usize) -> usize {
        if len < 56 { 1 } else { 1 + (usize::BITS - len.leading_zeros()).div_ceil(8) as usize }
    }

    fn legacy(input: usize) -> Bytes {
        use alloy_consensus::{SignableTransaction, TxEnvelope, TxLegacy};
        use alloy_eips::eip2718::Encodable2718;
        use alloy_primitives::{Address, Signature, TxKind, U256};
        let tx = TxLegacy {
            chain_id: Some(167_001),
            nonce: 7,
            gas_price: 1_000_000_000,
            gas_limit: 3_000_000,
            to: TxKind::Call(Address::repeat_byte(0x33)),
            value: U256::from(1),
            input: Bytes::from(vec![0xab; input]),
        }
        .into_signed(Signature::new(U256::from(1), U256::from(1), false));
        TxEnvelope::Legacy(tx).encoded_2718().into()
    }

    /// A legacy tx counts as an RLP byte string, like the EL's limit, not as a bare list.
    #[test]
    fn legacy_transactions_count_as_rlp_byte_strings() {
        for input in [0, 40, 1_000, 60_000] {
            let tx = legacy(input);
            assert!(tx[0] >= 0xc0, "a legacy transaction is an RLP list");
            let block = crate::ExecutionBlock {
                header: Default::default(),
                transactions: vec![tx.clone(), tx.clone()],
            };
            let item = rlp_header_len(tx.len()) + tx.len();
            let list = rlp_header_len(2 * item) + 2 * item;
            let payload = alloy_rlp::encode(&block.header).len() + list;
            assert_eq!(block.length(), rlp_header_len(payload) + payload, "input {input}");
        }

        let mut input = 123_000;
        let block = |input| crate::ExecutionBlock {
            header: Default::default(),
            transactions: vec![legacy(input)],
        };
        while block(input).length() < 124_000 {
            input += 1;
        }
        assert_eq!(block(input).length(), 124_000);
        assert!(check_execution_size(&block(input)).is_ok());
        assert_eq!(block(input + 1).length(), 124_001);
        assert!(check_execution_size(&block(input + 1)).is_err());
    }
}
