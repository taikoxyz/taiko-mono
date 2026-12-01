//! Header derivation and block-validity predicates. No I/O.
//!
//! [`expected_header`] derives every consensus-chosen field of the L2 block at height `H` from
//! the committed parent, the block's L1 anchor, the BFT time, the recovery generation, the
//! block's `missBitmap` and the chain constants. `PrepareProposal` builds with
//! [`payload_attributes`] of that header; `ProcessProposal` and `FinalizeBlock` recompute it and
//! compare with [`check_header`]. The remaining predicates cover anchor progress, anchor freshness,
//! back-pressure, checkpoint ancestry, the generation triple and the CometBFT `chain_id`.
//!
//! Execution results (state root, receipts root, transactions root, gas used and the zk gas in
//! `difficulty`) are not checked here: `engine_newPayload` validates them.

use std::{
    cmp::Ordering,
    fmt::{self, Debug, Write as _},
};

use alethia_reth_primitives::payload::attributes::TaikoPayloadAttributes;
use alloy_consensus::{EMPTY_OMMER_ROOT_HASH, EMPTY_ROOT_HASH, Header};
use alloy_eips::eip7685::EMPTY_REQUESTS_HASH;
use alloy_primitives::{Address, B64, B256, Bytes, U256};
use etna_core::extra_data::ExtraDataError;
/// The 29-byte block `extraData` codec of the portable Etna rules: [`encode_extra_data`],
/// [`decode_extra_data_prefix`] and [`decode_extra_data`] wrap it with this module's
/// violations.
pub use etna_core::extra_data::{
    BASEFEE_SHARING_PCTG, EXTRA_DATA_LEN, EXTRA_DATA_PREFIX_LEN, ExtraData, ExtraDataPrefix,
};
use protocol::shasta::{
    PayloadAttributesInput, build_payload_attributes, calculate_shasta_mix_hash,
    constants::calculate_next_etna_block_eip4396_base_fee_for_parent,
};

use crate::{
    config::ChainParams,
    types::{AnchorState, ParentInfo},
};

/// Deployment-core ruleset selection and planned-stop enforcement.
mod upgrade;
pub use upgrade::{check_rules_schedule, check_supported_rules};

/// CometBFT's `MaxChainIDLen`: the longest `chain_id` a genesis may carry, in bytes.
#[cfg(test)]
pub const MAX_CHAIN_ID_LEN: usize = 50;

/// Everything [`expected_header`] derives the header of height `height` from.
#[derive(Clone, Copy, Debug)]
pub struct HeaderInputs<'a> {
    /// CometBFT height `H` of the block, which is also its L2 block number (the genesis
    /// `initial_height` is `S + 1`, S being the Etna start).
    pub height: u64,
    /// The committed parent block (`H - 1`).
    pub parent: &'a ParentInfo,
    /// The block's L1 anchor: the one its witness proves, or the parent's when it carries none.
    pub anchor: &'a AnchorState,
    /// `floor(time_H)`: the block's BFT time, in whole seconds since the Unix epoch.
    pub bft_time_secs: u64,
    /// Recovery generation bound into the deployment chain-id digest.
    pub generation: u64,
    /// The block's `missBitmap`: bit `s` set for each seat `s` of a parent signer that the
    /// block's LastCommit marks missing; 0 for a generation's first block, which has none.
    pub miss_bitmap: u128,
    /// Locally chosen beneficiary; validators accept the certified block's beneficiary.
    pub beneficiary: Address,
    /// Chain constants (block gas limit).
    pub params: &'a ChainParams,
    /// EIP-4396 minimum base fee clamp of the L2 chain, in wei
    /// (`protocol::shasta::constants::min_base_fee_for_chain`).
    pub min_base_fee: u64,
}

/// The consensus-chosen header fields of one block.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ExpectedHeader {
    /// L2 block number, equal to the CometBFT height.
    pub number: u64,
    /// EL hash of the committed parent block.
    pub parent_hash: B256,
    /// Block timestamp in seconds: `max(parent.timestamp + 1, floor(time_H), anchor.timestamp)`.
    pub timestamp: u64,
    /// Coinbase and suggested fee recipient chosen by the certified proposer.
    pub beneficiary: Address,
    /// The 29-byte `[100 | generation | anchorNumber | missBitmap]` `extraData`
    /// ([`encode_extra_data`]).
    pub extra_data: Bytes,
    /// The anchor's L1 state root.
    pub parent_beacon_block_root: B256,
    /// `L2_BLOCK_GAS_LIMIT`, in gas: a chain constant (alethia-reth has no parent-delta
    /// gas-limit rule).
    pub gas_limit: u64,
    /// EIP-4396 base fee per gas, in wei.
    pub base_fee: u64,
    /// `mixHash` (`prevRandao`): computed from the parent's `difficulty` and the height with the
    /// Unzen formula (CONS-3.2-9; the shared `calculate_shasta_mix_hash`).
    pub mix_hash: B256,
}

/// Outcome of [`check_generation`] when the block's own generation fields agree.
///
/// It must be acted on (`#[must_use]`): dropping it would let a superseded chain go unnoticed.
///
/// ```compile_fail
/// #![deny(unused_must_use)]
/// abci::rules::check_generation(0, 0, 1).unwrap(); // the outcome is dropped
/// ```
///
/// ```
/// #![deny(unused_must_use)]
/// let outcome = abci::rules::check_generation(0, 0, 1).unwrap();
/// assert_eq!(outcome, abci::rules::GenerationCheck::Superseded);
/// ```
#[must_use = "a superseded chain must stop proposing and accepting blocks"]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum GenerationCheck {
    /// The chain, the block and the Inbox all carry the same generation.
    Ok,
    /// The Inbox has moved to a later generation: this chain is superseded. The caller sets the
    /// `superseded` status and rejects every proposal from then on.
    Superseded,
}

/// The longest `Debug` rendering, in characters, that a [`RuleViolation::HeaderField`] keeps of
/// a value (see [`RuleViolation::header_field`]).
pub const HEADER_FIELD_DEBUG_MAX: usize = 256;

/// Why a block, header or `chain_id` breaks a consensus rule.
#[derive(Debug, thiserror::Error, Clone, PartialEq, Eq)]
pub enum RuleViolation {
    /// The authenticated schedule selects a ruleset absent from this software.
    #[error("ruleset {rules} is unsupported; upgrade the node to continue")]
    UnsupportedRuleset {
        /// Ruleset selected by this block's anchor and timestamp.
        rules: u64,
    },
    /// The committed parent's timestamp reached the authenticated planned-stop time.
    #[error("planned stop reached at parent height {parent_height}")]
    PlannedStop {
        /// Last producible L2 block height.
        parent_height: u64,
    },
    /// The block height is not the parent's number plus one.
    #[error("height {height} does not follow parent block {parent}")]
    HeightMismatch {
        /// The block's height.
        height: u64,
        /// The committed parent's block number.
        parent: u64,
    },
    /// A header field differs from its derived value; the first differing field is reported.
    /// Built by [`RuleViolation::header_field`], which bounds both renderings.
    #[error("header field {field} is {got}, expected {expected}")]
    HeaderField {
        /// The `alloy_consensus::Header` field name.
        field: &'static str,
        /// The derived value, `Debug`-formatted, at most [`HEADER_FIELD_DEBUG_MAX`] characters
        /// plus `…`.
        expected: String,
        /// The header's value, `Debug`-formatted, at most [`HEADER_FIELD_DEBUG_MAX`] characters
        /// plus `…`.
        got: String,
    },
    /// A number does not fit its 6-byte `uint48` `extraData` slot.
    #[error("extraData field {field} value {value} does not fit in uint48")]
    ExtraDataOverflow {
        /// The [`ExtraData`] field name: `generation` or `anchor`.
        field: &'static str,
        /// The rejected value.
        value: u64,
    },
    /// The `extraData` of a ruleset 0 block is not exactly [`EXTRA_DATA_LEN`] bytes.
    #[error("extraData is {len} bytes, expected {EXTRA_DATA_LEN}")]
    ExtraDataLength {
        /// The rejected length, in bytes.
        len: usize,
    },
    /// The `extraData` is shorter than the [`EXTRA_DATA_PREFIX_LEN`]-byte prefix every ruleset
    /// keeps, so no ruleset can be selected for it.
    #[error("extraData is {len} bytes, shorter than its {EXTRA_DATA_PREFIX_LEN}-byte prefix")]
    ExtraDataTooShort {
        /// The rejected length, in bytes.
        len: usize,
    },
    /// The EIP-4396 base fee cannot be derived from the parent.
    #[error("cannot derive the base fee from parent block {parent}")]
    BaseFeeUnavailable {
        /// The parent's block number.
        parent: u64,
    },
    /// The anchor L1 block is older than the parent's anchor.
    #[error("anchor {anchor} is below the parent's anchor {parent}")]
    AnchorRegressed {
        /// The parent's anchor L1 block number.
        parent: u64,
        /// The block's anchor L1 block number.
        anchor: u64,
    },
    /// The anchor L1 block precedes the current generation's L1 origin: `L1_0` for generation 0,
    /// R after a governance recovery (spec 3.4 rule 3).
    #[error("anchor {anchor} is below the generation's L1 origin {origin}")]
    AnchorBeforeActivation {
        /// The block's anchor L1 block number.
        anchor: u64,
        /// The current generation's L1 origin block number.
        origin: u64,
    },
    /// The block is more than its generation's `maxAnchorAge` younger than its anchor L1 block.
    #[error("anchor is {age} s older than the block, above the maximum anchor age of {max} s")]
    AnchorTooOld {
        /// `block.timestamp - anchor.timestamp` (0 when the anchor is not older), in seconds.
        age: u64,
        /// The generation's `maxAnchorAge`, in seconds.
        max: u64,
    },
    /// The unsettled depth `H - lastCheckpoint.height` exceeds the unsettled-block limit `U`.
    #[error("unsettled depth {depth} exceeds the limit {limit}")]
    BackPressure {
        /// `H - lastCheckpoint.height`, in L2 blocks (0 when the checkpoint is not behind).
        depth: u64,
        /// `U`, the unsettled-block limit, in L2 blocks.
        limit: u64,
    },
    /// The `extraData` generation differs from the `chain_id` generation.
    #[error("extraData generation {extra} differs from the chain generation {chain}")]
    GenerationMismatch {
        /// Generation authenticated by the deployment domain.
        chain: u64,
        /// Generation in the block's `extraData`.
        extra: u64,
    },
    /// The chain claims a generation the Inbox has not reached yet.
    #[error("chain generation {chain} is ahead of the Inbox recoveryGeneration {inbox}")]
    GenerationAhead {
        /// Generation authenticated by the deployment domain.
        chain: u64,
        /// The Inbox `recoveryGeneration` proven at the anchor.
        inbox: u64,
    },
    /// The `extraData` `missBitmap` differs from the one the block's LastCommit gives: bit `s`
    /// set exactly for each seat `s` that a validator missing from it holds in the parent's
    /// post-state.
    #[error("extraData missBitmap is {got:#x}, expected {expected:#x}")]
    MissBitmap {
        /// The bitmap the block's LastCommit and the parent's key-to-seat words give.
        expected: u128,
        /// The bitmap in the block's `extraData`.
        got: u128,
    },
    /// The CometBFT chain ID does not match this deployment domain.
    #[error("chain_id {chain_id:?} does not match the deployment domain for L2 {l2_chain_id}")]
    InvalidChainId {
        /// The rejected `chain_id`.
        chain_id: String,
        /// The L2 EVM chain id it must name.
        l2_chain_id: u64,
    },
    /// The anchor proves a `lastCheckpoint` above the committed parent: L1 settled a height this
    /// chain has not decided, so the anchored history is not this chain's.
    #[error("anchored lastCheckpoint height {checkpoint} is above the parent height {parent}")]
    CheckpointAboveParent {
        /// `lastCheckpoint.height` proven by the anchor.
        checkpoint: u64,
        /// The committed parent's height.
        parent: u64,
    },
    /// The anchor proves a `lastCheckpoint` hash that differs from the local chain's block at
    /// that height: L1 settled another history.
    #[error(
        "anchored lastCheckpoint {proven} at height {height} differs from the local block {local}"
    )]
    CheckpointConflict {
        /// `lastCheckpoint.height` proven by the anchor.
        height: u64,
        /// `lastCheckpoint.hash` proven by the anchor.
        proven: B256,
        /// The local chain's EL block hash at that height.
        local: B256,
    },
}

impl From<ExtraDataError> for RuleViolation {
    /// [`RuleViolation::ExtraDataLength`], [`RuleViolation::ExtraDataTooShort`] or
    /// [`RuleViolation::ExtraDataOverflow`].
    fn from(error: ExtraDataError) -> Self {
        match error {
            ExtraDataError::Length(len) => Self::ExtraDataLength { len },
            ExtraDataError::PrefixLength(len) => Self::ExtraDataTooShort { len },
            ExtraDataError::Overflow { field, value } => Self::ExtraDataOverflow { field, value },
        }
    }
}

impl RuleViolation {
    /// A [`RuleViolation::HeaderField`] for `field`, rendering `expected` and `got` with
    /// `Debug` but keeping at most [`HEADER_FIELD_DEBUG_MAX`] characters of each (a longer
    /// rendering is cut and ends in `…`): proposer-controlled fields such as `extraData` can be
    /// as large as a block, and must not become equally large error strings or log lines.
    pub fn header_field(field: &'static str, expected: &dyn Debug, got: &dyn Debug) -> Self {
        Self::HeaderField { field, expected: bounded_debug(expected), got: bounded_debug(got) }
    }

    /// A stable snake_case label of the variant, for the rejection-reason metric.
    pub fn label(&self) -> &'static str {
        match self {
            Self::UnsupportedRuleset { .. } => "unsupported_ruleset",
            Self::PlannedStop { .. } => "planned_stop",
            Self::HeightMismatch { .. } => "height_mismatch",
            Self::HeaderField { .. } => "header_field",
            Self::ExtraDataOverflow { .. } => "extra_data_overflow",
            Self::ExtraDataLength { .. } => "extra_data_length",
            Self::ExtraDataTooShort { .. } => "extra_data_too_short",
            Self::BaseFeeUnavailable { .. } => "base_fee_unavailable",
            Self::AnchorRegressed { .. } => "anchor_regressed",
            Self::AnchorBeforeActivation { .. } => "anchor_before_activation",
            Self::AnchorTooOld { .. } => "anchor_too_old",
            Self::BackPressure { .. } => "back_pressure",
            Self::GenerationMismatch { .. } => "generation_mismatch",
            Self::GenerationAhead { .. } => "generation_ahead",
            Self::MissBitmap { .. } => "miss_bitmap",
            Self::InvalidChainId { .. } => "invalid_chain_id",
            Self::CheckpointAboveParent { .. } => "checkpoint_above_parent",
            Self::CheckpointConflict { .. } => "checkpoint_conflict",
        }
    }

    /// Whether the anchor's proven `lastCheckpoint` contradicts the local chain
    /// ([`check_checkpoint`]): an alert, since L1 then records a history other than this one.
    pub fn is_checkpoint_conflict(&self) -> bool {
        matches!(self, Self::CheckpointAboveParent { .. } | Self::CheckpointConflict { .. })
    }
}

/// The block timestamp `max(parent_ts + 1, bft_secs, anchor_ts)`, all in seconds.
///
/// The parent bound keeps timestamps strictly increasing even when `floor(time_H)` does not
/// advance past the parent (strict equality with BFT time could deadlock a height). Saturates at
/// `u64::MAX`.
pub fn block_timestamp(parent_ts: u64, bft_secs: u64, anchor_ts: u64) -> u64 {
    parent_ts.saturating_add(1).max(bft_secs).max(anchor_ts)
}

/// Encodes the 29-byte Etna `extraData`
/// `[basefeeSharingPctg | generation u48 BE | anchor u48 BE | missBitmap u128 BE]`: the slot that
/// held the proposal id before Etna carries the recovery generation, so the EL block hash an L1
/// checkpoint pins commits to it, and the block-start staking call takes its generation and
/// `missBitmap` arguments from it.
///
/// Fails with [`RuleViolation::ExtraDataOverflow`] when `generation` or `anchor` exceeds
/// `uint48`.
pub fn encode_extra_data(extra: &ExtraData) -> Result<Bytes, RuleViolation> {
    Ok(Bytes::copy_from_slice(&extra.encode()?))
}

/// Decodes the deployment-core prefix of an Etna `extraData`, its first
/// [`EXTRA_DATA_PREFIX_LEN`] bytes: the sharing byte, the generation and the anchor number,
/// which every ruleset keeps. Every path that needs only the generation or the anchor, or that
/// has yet to select the block's ruleset, decodes this and nothing after it.
///
/// Fails with [`RuleViolation::ExtraDataTooShort`] when the bytes are shorter than the prefix, and
/// with a [`RuleViolation::HeaderField`] of `extra_data` (expected and found sharing byte) when
/// the first byte is not [`BASEFEE_SHARING_PCTG`]: every Etna block carries 100 there, so no
/// other value is an Etna `extraData`.
pub fn decode_extra_data_prefix(bytes: &[u8]) -> Result<ExtraDataPrefix, RuleViolation> {
    let prefix = ExtraDataPrefix::decode(bytes)?;
    if prefix.basefee_sharing_pctg != BASEFEE_SHARING_PCTG {
        return Err(RuleViolation::header_field(
            "extra_data",
            &BASEFEE_SHARING_PCTG,
            &prefix.basefee_sharing_pctg,
        ));
    }
    Ok(prefix)
}

/// Decodes an Etna `extraData` under ruleset 0, whose layout fixes the bytes after the
/// deployment-core prefix: the 16-byte `missBitmap` and a total of [`EXTRA_DATA_LEN`] bytes.
/// Callers apply it only to a block they know runs ruleset 0, after its ruleset is selected
/// ([`decode_extra_data_prefix`] serves before).
///
/// Fails with [`RuleViolation::ExtraDataLength`] unless the bytes are exactly
/// [`EXTRA_DATA_LEN`] long, and as [`decode_extra_data_prefix`] on a sharing byte other than
/// [`BASEFEE_SHARING_PCTG`].
pub fn decode_extra_data(bytes: &[u8]) -> Result<ExtraData, RuleViolation> {
    let extra = ExtraData::decode(bytes)?;
    decode_extra_data_prefix(bytes)?;
    Ok(extra)
}

/// Whether the certified `proposer` is a member of `signers`, the set that signs the block.
pub fn is_validator(
    signers: &[crate::valstate::ValEntry],
    proposer: tendermint::account::Id,
) -> bool {
    signers.iter().any(|entry| entry.key.address().as_slice() == proposer.as_bytes())
}

/// Derives the consensus-chosen header fields of height `i.height`.
///
/// Fails when the height does not follow the parent ([`RuleViolation::HeightMismatch`]), when the
/// generation or anchor number exceeds `uint48`, or when the base fee cannot be derived.
pub fn expected_header(i: &HeaderInputs<'_>) -> Result<ExpectedHeader, RuleViolation> {
    let parent = i.parent;
    if parent.number.checked_add(1) != Some(i.height) {
        return Err(RuleViolation::HeightMismatch { height: i.height, parent: parent.number });
    }

    // ENC-A-10a: every Etna block, S + 1 included, targets 4 s blocks.
    let base_fee = calculate_next_etna_block_eip4396_base_fee_for_parent(
        parent.number,
        parent.gas_limit,
        parent.gas_used,
        parent.timestamp,
        Some(parent.base_fee),
        parent.grandparent_timestamp,
        i.min_base_fee,
    )
    .ok_or(RuleViolation::BaseFeeUnavailable { parent: parent.number })?;

    Ok(ExpectedHeader {
        number: i.height,
        parent_hash: parent.hash,
        timestamp: block_timestamp(parent.timestamp, i.bft_time_secs, i.anchor.timestamp),
        beneficiary: i.beneficiary,
        extra_data: encode_extra_data(&ExtraData {
            basefee_sharing_pctg: BASEFEE_SHARING_PCTG,
            generation: i.generation,
            anchor: i.anchor.number,
            miss_bitmap: i.miss_bitmap,
        })?,
        parent_beacon_block_root: i.anchor.state_root,
        gas_limit: i.params.block_gas_limit,
        base_fee,
        mix_hash: calculate_shasta_mix_hash(B256::from(parent.difficulty), i.height),
    })
}

/// Checks a proposed header against its derived fields and the Etna body commitments.
///
/// Compares, in order, the nine [`ExpectedHeader`] fields, then the fixed fields of
/// [`check_fixed_fields`], and reports the first mismatch as [`RuleViolation::HeaderField`].
/// Execution results are left to the EL.
pub fn check_header(h: &Header, e: &ExpectedHeader) -> Result<(), RuleViolation> {
    field_eq("number", e.number, h.number)?;
    field_eq("parent_hash", e.parent_hash, h.parent_hash)?;
    field_eq("timestamp", e.timestamp, h.timestamp)?;
    field_eq("beneficiary", e.beneficiary, h.beneficiary)?;
    field_eq("extra_data", &e.extra_data, &h.extra_data)?;
    field_eq(
        "parent_beacon_block_root",
        Some(e.parent_beacon_block_root),
        h.parent_beacon_block_root,
    )?;
    field_eq("gas_limit", e.gas_limit, h.gas_limit)?;
    field_eq("base_fee_per_gas", Some(e.base_fee), h.base_fee_per_gas)?;
    field_eq("mix_hash", e.mix_hash, h.mix_hash)?;
    check_fixed_fields(h)
}

/// Checks the header fields every Etna block carries with the same value, in order:
/// `withdrawals_root == EMPTY_ROOT_HASH`, `blob_gas_used == 0`, `excess_blob_gas == 0`,
/// `requests_hash == EMPTY_REQUESTS_HASH`, `ommers_hash == EMPTY_OMMER_ROOT_HASH`, no
/// `block_access_list_hash`, no `slot_number` and `nonce == 0`. Reports the first mismatch as
/// [`RuleViolation::HeaderField`].
pub fn check_fixed_fields(h: &Header) -> Result<(), RuleViolation> {
    field_eq("withdrawals_root", Some(EMPTY_ROOT_HASH), h.withdrawals_root)?;
    field_eq("blob_gas_used", Some(0), h.blob_gas_used)?;
    field_eq("excess_blob_gas", Some(0), h.excess_blob_gas)?;
    field_eq("requests_hash", Some(EMPTY_REQUESTS_HASH), h.requests_hash)?;
    field_eq("ommers_hash", EMPTY_OMMER_ROOT_HASH, h.ommers_hash)?;
    field_eq("block_access_list_hash", None, h.block_access_list_hash)?;
    field_eq("slot_number", None, h.slot_number)?;
    field_eq("nonce", B64::ZERO, h.nonce)
}

/// `Ok` iff `expected == got`, else a [`RuleViolation::HeaderField`] naming `field`
/// ([`RuleViolation::header_field`]).
fn field_eq<T: PartialEq + Debug>(
    field: &'static str,
    expected: T,
    got: T,
) -> Result<(), RuleViolation> {
    if expected == got {
        return Ok(());
    }
    Err(RuleViolation::header_field(field, &expected, &got))
}

/// `value`'s `Debug` rendering cut to [`HEADER_FIELD_DEBUG_MAX`] characters plus `…` when
/// longer; formatting stops at the bound, so a huge value is never rendered in full.
fn bounded_debug(value: &dyn Debug) -> String {
    let mut out = Bounded { text: String::new(), chars: 0, cut: false };
    // `Bounded` fails the write once full, which ends the formatting early.
    let _ = write!(out, "{value:?}");
    if out.cut {
        out.text.push('…');
    }
    out.text
}

/// A [`fmt::Write`] sink that keeps the first [`HEADER_FIELD_DEBUG_MAX`] characters and fails
/// once more arrive.
struct Bounded {
    /// The characters kept so far.
    text: String,
    /// How many characters `text` holds.
    chars: usize,
    /// Whether characters beyond the bound were dropped.
    cut: bool,
}

impl fmt::Write for Bounded {
    /// Appends `s` up to the bound; fails (stopping the formatter) when `s` does not fit.
    fn write_str(&mut self, s: &str) -> fmt::Result {
        for c in s.chars() {
            if self.chars == HEADER_FIELD_DEBUG_MAX {
                self.cut = true;
                return Err(fmt::Error);
            }
            self.text.push(c);
            self.chars += 1;
        }
        Ok(())
    }
}

/// Builds the `engine_forkchoiceUpdated` payload attributes for `e`.
///
/// `tx_list` is the explicit transaction list of a forced inclusion block (an RLP list of
/// transactions, which the EL builds the block from alone, skipping the ones it cannot include)
/// or `None` for an ordinary block, which the EL builds from its own txpool (user transactions
/// travel over EL devp2p). Withdrawals are present but empty; the L1 origin records the anchor
/// number (from `e.extra_data`) and `anchor_hash`, is forced exactly when `tx_list` is given and
/// carries a zero signature. The payload id is stamped from `e.parent_hash` (and `tx_list`).
///
/// # Panics
///
/// If `e.extra_data` is not a 29-byte Etna `extraData`, which [`expected_header`] guarantees.
pub fn payload_attributes(
    e: &ExpectedHeader,
    anchor_hash: B256,
    tx_list: Option<Bytes>,
) -> TaikoPayloadAttributes {
    let anchor_number = decode_extra_data(&e.extra_data)
        .expect("ExpectedHeader::extra_data is a 29-byte Etna extraData")
        .anchor;
    let is_forced_inclusion = tx_list.is_some();
    let mut attrs = build_payload_attributes(PayloadAttributesInput {
        beneficiary: e.beneficiary,
        timestamp: e.timestamp,
        mix_hash: e.mix_hash,
        gas_limit: e.gas_limit,
        tx_list,
        extra_data: e.extra_data.clone(),
        base_fee_per_gas: U256::from(e.base_fee),
        block_number: e.number,
        l1_block_height: Some(U256::from(anchor_number)),
        l1_block_hash: Some(anchor_hash),
        is_forced_inclusion,
        signature: [0; 65],
        parent_beacon_block_root: Some(e.parent_beacon_block_root),
        anchor_transaction: None,
    });
    // The EL enforces the consensus block size bound while it selects transactions, measuring
    // the block as `check_execution_size` does: every transaction, legacy included, counts as
    // an RLP byte string of its EIP-2718 bytes, like the envelope.
    attrs.max_block_bytes = Some(124_000);
    attrs.l1_origin.build_payload_args_id =
        alethia_reth_primitives::payload::builder::payload_id_taiko(
            &e.parent_hash,
            &attrs,
            alethia_reth_primitives::payload::builder::PAYLOAD_ID_VERSION_V2,
        )
        .0
        .0;
    attrs
}

/// Checks a block's anchor L1 block number.
///
/// In order: `anchor >= parent_anchor` ([`RuleViolation::AnchorRegressed`]) and `anchor >=
/// origin`, the current generation's L1 origin (`L1_0`, or R after a recovery;
/// [`RuleViolation::AnchorBeforeActivation`]). Nothing else floors the anchor: how far it lags
/// the block's time is bounded by [`check_anchor_freshness`] instead.
pub fn check_anchor_progress(
    parent_anchor: u64,
    anchor: u64,
    origin: u64,
) -> Result<(), RuleViolation> {
    if anchor < parent_anchor {
        return Err(RuleViolation::AnchorRegressed { parent: parent_anchor, anchor });
    }
    if anchor < origin {
        return Err(RuleViolation::AnchorBeforeActivation { anchor, origin });
    }
    Ok(())
}

/// Anchor freshness: `block_timestamp - anchor_timestamp <= max_anchor_age`, all in seconds,
/// with the age saturating at 0 when the anchor is not older than the block.
///
/// `block_timestamp` is the derived [`block_timestamp`] of the block and `max_anchor_age` the
/// `maxAnchorAge` of the origin record of the block's generation. Anchor progress alone does not
/// bound how old an anchor gets; this rule does, so the L1 state a block reads (such as the
/// forced inclusion queue) lags its timestamp by at most `maxAnchorAge`. The inputs are fixed by
/// the proposal and its committed parent; advancing a validator's local finalized head cannot
/// change this age. This bounds block time, not elapsed wall-clock inclusion time.
pub fn check_anchor_freshness(
    block_timestamp: u64,
    anchor_timestamp: u64,
    max_anchor_age: u64,
) -> Result<(), RuleViolation> {
    let age = block_timestamp.saturating_sub(anchor_timestamp);
    if age > max_anchor_age {
        return Err(RuleViolation::AnchorTooOld { age, max: max_anchor_age });
    }
    Ok(())
}

/// Back-pressure: `height - last_checkpoint_height <= limit`, with the depth saturating at
/// 0 when the checkpoint is not behind `height`. `limit` is `U`, the unsettled-block limit.
pub fn check_back_pressure(
    height: u64,
    last_checkpoint_height: u64,
    limit: u64,
) -> Result<(), RuleViolation> {
    let depth = height.saturating_sub(last_checkpoint_height);
    if depth > limit {
        return Err(RuleViolation::BackPressure { depth, limit });
    }
    Ok(())
}

/// The height half of [`check_checkpoint`]: `checkpoint_height <= parent_height`. It needs no
/// local block, so callers check it before they look one up.
pub fn check_checkpoint_height(
    parent_height: u64,
    checkpoint_height: u64,
) -> Result<(), RuleViolation> {
    if checkpoint_height > parent_height {
        return Err(RuleViolation::CheckpointAboveParent {
            checkpoint: checkpoint_height,
            parent: parent_height,
        });
    }
    Ok(())
}

/// Checkpoint ancestry, applied whenever a block carries an anchor witness: the anchor's proven
/// `lastCheckpoint` is at most the committed parent's height
/// ([`RuleViolation::CheckpointAboveParent`]) and its hash is `local_hash`, the EL block hash at
/// that height on the local authenticated chain ([`RuleViolation::CheckpointConflict`]).
pub fn check_checkpoint(
    parent_height: u64,
    checkpoint_height: u64,
    checkpoint_hash: B256,
    local_hash: B256,
) -> Result<(), RuleViolation> {
    check_checkpoint_height(parent_height, checkpoint_height)?;
    if checkpoint_hash != local_hash {
        return Err(RuleViolation::CheckpointConflict {
            height: checkpoint_height,
            proven: checkpoint_hash,
            local: local_hash,
        });
    }
    Ok(())
}

/// Checks the generation triple of a block.
///
/// `chain` is the `chain_id` suffix, `extra` the block's `extraData` generation and `inbox` the
/// Inbox `recoveryGeneration` proven at the anchor. `chain != extra` is a
/// [`RuleViolation::GenerationMismatch`]; otherwise an Inbox ahead of the chain yields
/// [`GenerationCheck::Superseded`] and an Inbox behind it a [`RuleViolation::GenerationAhead`].
pub fn check_generation(
    chain: u64,
    extra: u64,
    inbox: u64,
) -> Result<GenerationCheck, RuleViolation> {
    if chain != extra {
        return Err(RuleViolation::GenerationMismatch { chain, extra });
    }
    match inbox.cmp(&chain) {
        Ordering::Greater => Ok(GenerationCheck::Superseded),
        Ordering::Less => Err(RuleViolation::GenerationAhead { chain, inbox }),
        Ordering::Equal => Ok(GenerationCheck::Ok),
    }
}

/// Recomputes the signing domain from deployment configuration and an explicit generation.
pub fn chain_id_for(
    params: &ChainParams,
    generation: u64,
) -> Result<String, crate::domain::DomainError> {
    crate::domain::chain_id(&crate::domain::DeploymentDomain {
        l1_chain_id: params.l1_chain_id,
        l2_chain_id: U256::from(params.l2_chain_id),
        inbox: params.inbox,
        generation,
    })
}

/// Verifies a chain identifier against an independently authenticated generation.
pub fn check_chain_id(
    chain_id: &str,
    params: &ChainParams,
    generation: u64,
) -> Result<(), RuleViolation> {
    if chain_id_for(params, generation).is_ok_and(|expected| expected == chain_id) {
        return Ok(());
    }
    Err(RuleViolation::InvalidChainId {
        chain_id: chain_id.into(),
        l2_chain_id: params.l2_chain_id,
    })
}

#[cfg(test)]
mod tests;
