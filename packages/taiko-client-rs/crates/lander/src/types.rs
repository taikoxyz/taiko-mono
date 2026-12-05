//! Serializable, immutable contexts. Contract-independent facts remain separate from ABI types.

use crate::native::{Block, Commit, RawBlock};
use abci::{
    AccountWitness, AnchorState, AnchorWitness, GenesisRecord, RawL1Header, fallback::FallbackKeys,
    key::ConsensusKey,
};
use alloy_consensus::Header;
use alloy_primitives::{Address, B256, Bytes, U256};
use prost::Message;
use serde::{Deserialize, Serialize};
use tendermint_proto::v0_38::types::{Commit as RawCommit, Header as RawHeader};

use crate::{
    blob::PreparedBlobs,
    committee::Validators,
    contracts::IEtnaInbox::LandInput,
    error::{LanderError, Result},
};

/// EIP-1967 implementation slot.
pub(crate) const IMPLEMENTATION_SLOT: B256 =
    alloy_primitives::b256!("360894a13ba1a3210667c828492db98dca3e2076cc3735a920a3ca505d382bbc");

/// Checks that, under S's state root, the L2 SignalService and `EtnaStaking` proxies hold their
/// built-in implementations. Only a batch from S on a switching network carries these witnesses.
pub(crate) fn verify_start_witness(
    snapshot: &LandingSnapshot,
    parent_header: &Header,
    params: &abci::ChainParams,
    signal_service: Option<&AccountWitness>,
    staking: Option<&AccountWitness>,
) -> Result<()> {
    let Some(config) = params
        .switch
        .as_ref()
        .filter(|_| snapshot.checkpoint_height == snapshot.genesis.genesis_height)
    else {
        if signal_service.is_some() || staking.is_some() {
            return Err(LanderError::Safety("unexpected start proxy witness".into()));
        }
        return Ok(());
    };
    let (Some(signal_service), Some(staking)) = (signal_service, staking) else {
        return Err(LanderError::Unavailable(
            "first landing requires the L2 SignalService and EtnaStaking implementation proofs \
             at S"
                .into(),
        ));
    };
    if parent_header.number != snapshot.genesis.genesis_height ||
        parent_header.hash_slow() != snapshot.genesis.genesis_hash ||
        parent_header.state_root != snapshot.genesis.genesis_state_root ||
        parent_header.timestamp >= config.fork_timestamp
    {
        return Err(LanderError::Safety("start proxy witness contradicts the S header".into()));
    }
    // Ties the staking proxy checked below to the one the configuration hash commits.
    if snapshot.config_hash != params.config_hash() {
        return Err(LanderError::Configuration(
            "Inbox configuration hash does not commit the configured staking proxy".into(),
        ));
    }
    for (contract, witness, proxy, built_in) in [
        (
            "SignalService",
            signal_service,
            abci::l2_signal_service_address(params.l2_chain_id),
            config.signal_service_implementation,
        ),
        ("EtnaStaking", staking, params.staking, config.staking_implementation),
    ] {
        if witness.address != proxy {
            return Err(LanderError::Safety(format!(
                "start {contract} witness proves another account than its proxy"
            )));
        }
        let storage = abci::l1::mpt::verify_account_witness(
            parent_header.state_root,
            witness,
            &[IMPLEMENTATION_SLOT],
        )
        .map_err(|error| {
            LanderError::Safety(format!("start {contract} implementation proof: {error}"))
        })?;
        let value = storage.get(IMPLEMENTATION_SLOT).expect("verified implementation slot");
        if value >> 160 != U256::ZERO || Address::from_word(B256::from(value)) != built_in {
            return Err(LanderError::Safety(format!(
                "start L2 {contract} implementation differs from switch configuration"
            )));
        }
    }
    Ok(())
}

/// Decode a protocol uint48 carried in an ABI uint256 without truncation.
pub fn protocol_u48(value: U256) -> Result<u64> {
    if value >= U256::from(1u64 << 48) {
        return Err(LanderError::Safety("protocol integer exceeds uint48".into()));
    }
    Ok(value.to::<u64>())
}

/// Blob sidecar format of the target L1 fork.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SidecarMode {
    /// EIP-4844 blob proofs.
    Eip4844,
    /// EIP-7594 cell proofs.
    Eip7594,
}

/// Operator capacity budgets, additionally clamped by fixed V6 protocol ceilings.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Limits {
    /// Maximum complete blocks in one batch, bounded by the deployed Inbox.
    pub max_blocks: usize,
    /// Maximum blobs in one transaction, bounded by the target L1 fork.
    pub max_blobs: usize,
    /// Maximum encoded V6 payload bytes (version byte plus compressed list).
    pub max_payload_bytes: usize,
    /// Maximum bytes of one protobuf block, commit, published header or execution block.
    pub max_message_bytes: usize,
    /// Maximum bytes of the V6 payload's RLP list after decompression.
    pub max_decompressed_bytes: usize,
}

impl Limits {
    /// Rejects zero limits.
    pub fn validate(&self) -> Result<()> {
        if self.max_blocks == 0 ||
            self.max_blobs == 0 ||
            self.max_payload_bytes == 0 ||
            self.max_message_bytes == 0 ||
            self.max_decompressed_bytes == 0
        {
            return Err(LanderError::Configuration(
                "all batch and codec limits must be nonzero".into(),
            ));
        }
        Ok(())
    }
}

/// Inbox facts pinned to `l1_block_hash`.
///
/// `checkpoint_*` hold the latest checkpoint c when read; inside a [`PreparedBatch`] they are
/// the batch's fixed proof origin p, while c may advance on L1.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct LandingSnapshot {
    /// L1 block hash to which all Inbox reads are pinned.
    pub l1_block_hash: B256,
    /// Number of that L1 block.
    pub l1_block_number: u64,
    /// L1 chain id, a full uint256 in the statement.
    pub l1_chain_id: U256,
    /// L2 chain id.
    pub l2_chain_id: u64,
    /// Inbox proxy address.
    pub inbox: Address,
    /// Recovery generation.
    pub generation: u64,
    /// Verified recovery origin; absent for generation zero.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery: Option<abci::recovery::RecoveryOrigin>,
    /// Canonical RLP recovery evidence.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery_witness: Option<Bytes>,
    /// Checkpoint height (c when read, p in a batch).
    pub checkpoint_height: u64,
    /// Checkpoint L2 block hash.
    pub checkpoint_hash: B256,
    /// Checkpoint Comet hash from its landing record.
    pub checkpoint_comet_hash: B256,
    /// Forced inclusion queue `head` (slot 281, bits 0–47).
    pub forced_inclusion_head: u64,
    /// Forced inclusion queue `tail` (slot 281, bits 48–95).
    pub forced_inclusion_tail: u64,
    /// Authenticated genesis record.
    pub genesis: GenesisRecord,
    /// Configuration hash (slot 269).
    pub config_hash: B256,
    /// Raw L1 header authenticating every snapshot storage field.
    #[serde(with = "rlp_serde")]
    pub l1_header: RawL1Header,
    /// Inbox account and storage proof for the snapshot slots.
    pub inbox_witness: AccountWitness,
}

impl LandingSnapshot {
    /// Height preceding the first block of this generation.
    pub fn origin_height(&self) -> u64 {
        self.recovery.as_ref().map_or(self.genesis.genesis_height, |r| r.height)
    }
}

/// A complete CometBFT block paired with the decision certificate for that same height.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(try_from = "CertifiedBlockWire", into = "CertifiedBlockWire")]
pub struct CertifiedBlock {
    /// Validated domain projection.
    pub block: Block,
    /// Original canonical block protobuf. Signed roots hash these exact bytes (evidence included),
    /// which a domain round trip could alter.
    pub raw_block: Bytes,
    /// Commit for `block`.
    pub commit: Commit,
}

/// Journal wire form, protobufs only: domain JSON can rewrite evidence and drops a Unix-epoch
/// vote time.
#[derive(Clone, Serialize, Deserialize)]
struct CertifiedBlockWire {
    /// Canonical original block protobuf.
    #[serde(with = "protobuf_serde")]
    raw_block: Bytes,
    /// Canonical commit protobuf.
    #[serde(with = "protobuf_serde")]
    raw_commit: Bytes,
}

/// Canonical padded base64 serde for protobuf bytes.
mod protobuf_serde {
    use alloy_primitives::Bytes;
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serializer};

    /// Serializes as padded standard base64.
    pub fn serialize<S: Serializer>(
        bytes: &Bytes,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        serializer.serialize_str(&STANDARD.encode(bytes))
    }

    /// Rejects invalid or noncanonical base64.
    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Bytes, D::Error> {
        decode(String::deserialize(deserializer)?)
    }

    /// Decodes padded standard base64, refusing any other form.
    pub(super) fn decode<E: serde::de::Error>(encoded: String) -> std::result::Result<Bytes, E> {
        let bytes = STANDARD.decode(&encoded).map_err(E::custom)?;
        if STANDARD.encode(&bytes) != encoded {
            return Err(E::custom("noncanonical protobuf base64"));
        }
        Ok(bytes.into())
    }
}

/// [`protobuf_serde`] for an optional protobuf: `null` when absent.
mod protobuf_serde_option {
    use alloy_primitives::Bytes;
    use base64::{Engine as _, engine::general_purpose::STANDARD};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    /// Serializes a present protobuf as padded standard base64.
    pub fn serialize<S: Serializer>(
        bytes: &Option<Bytes>,
        serializer: S,
    ) -> std::result::Result<S::Ok, S::Error> {
        bytes.as_ref().map(|bytes| STANDARD.encode(bytes)).serialize(serializer)
    }

    /// Rejects invalid or noncanonical base64 of a present protobuf.
    pub fn deserialize<'de, D: Deserializer<'de>>(
        deserializer: D,
    ) -> std::result::Result<Option<Bytes>, D::Error> {
        Option::<String>::deserialize(deserializer)?.map(super::protobuf_serde::decode).transpose()
    }
}

impl CertifiedBlock {
    /// Builds a pair from the original protobuf, keeping its exact bytes.
    pub fn from_raw(raw: RawBlock, commit: Commit) -> Result<Self> {
        let raw_block = Bytes::from(raw.encode_to_vec());
        let block = domain_block(raw)
            .map_err(|e| LanderError::Encoding(format!("invalid CometBFT block protobuf: {e}")))?;
        Ok(Self { block, raw_block, commit })
    }

    /// Decodes the canonical witness and rejects any disagreement with its domain projection.
    pub fn block_proto(&self) -> Result<RawBlock> {
        let raw = RawBlock::decode(self.raw_block.as_ref()).map_err(|e| {
            LanderError::Encoding(format!("invalid original CometBFT block protobuf: {e}"))
        })?;
        if raw.encode_to_vec().as_slice() != self.raw_block.as_ref() {
            return Err(LanderError::Encoding("noncanonical original block protobuf".into()));
        }
        let projection = domain_block(raw.clone())
            .map_err(|e| LanderError::Encoding(format!("invalid original CometBFT block: {e}")))?;
        if projection != self.block {
            return Err(LanderError::Safety("original block differs from domain projection".into()));
        }
        Ok(raw)
    }
}

/// The domain projection of `raw`.
///
/// Nothing reads the projection's evidence; body verification hashes the original evidence
/// bytes, which may hold forms CometBFT commits but the domain conversion would reject.
fn domain_block(raw: RawBlock) -> std::result::Result<Block, String> {
    raw.try_into()
}

impl TryFrom<CertifiedBlockWire> for CertifiedBlock {
    type Error = LanderError;

    /// Restores the pair from canonical original bytes.
    fn try_from(wire: CertifiedBlockWire) -> Result<Self> {
        let raw = RawBlock::decode(wire.raw_block.as_ref()).map_err(|e| {
            LanderError::Encoding(format!("invalid restored CometBFT block protobuf: {e}"))
        })?;
        let raw_commit = RawCommit::decode(wire.raw_commit.as_ref()).map_err(|e| {
            LanderError::Encoding(format!("invalid restored CometBFT commit protobuf: {e}"))
        })?;
        if raw_commit.encode_to_vec().as_slice() != wire.raw_commit.as_ref() {
            return Err(LanderError::Encoding("noncanonical restored commit protobuf".into()));
        }
        let commit = raw_commit
            .try_into()
            .map_err(|e| LanderError::Encoding(format!("invalid restored CometBFT commit: {e}")))?;
        let pair = Self::from_raw(raw, commit)?;
        if pair.raw_block != wire.raw_block {
            return Err(LanderError::Encoding("noncanonical restored block protobuf".into()));
        }
        Ok(pair)
    }
}

impl From<CertifiedBlock> for CertifiedBlockWire {
    /// Persists the original block and commit protobufs.
    fn from(pair: CertifiedBlock) -> Self {
        Self {
            raw_block: pair.raw_block,
            raw_commit: RawCommit::from(pair.commit).encode_to_vec().into(),
        }
    }
}

/// Immutable public inputs and authenticated host context of a prepared landing job.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PreparedBatch {
    /// Inbox state the batch extends; its `checkpoint_*` fields are the proof origin p.
    pub snapshot: LandingSnapshot,
    /// EL header of p.
    pub parent_header: Header,
    /// Timestamp of p's parent; zero when p is genesis.
    pub grandparent_timestamp: u64,
    /// p's anchor; at the generation's start, the origin anchor, whose words no rule reads.
    pub parent_anchor: AnchorState,
    /// The reference header and the starting Inbox facts proven under its root.
    #[serde(with = "rlp_serde")]
    pub starting_inbox_witness: AnchorWitness,
    /// p's anchor witness; present exactly when p is above the generation's start o.
    #[serde(with = "rlp_serde_option")]
    pub p_anchor_witness: Option<AnchorWitness>,
    /// The origin record's fallback key list, which signs o + 1 and o + 2 at power 1 each.
    pub origin_fallback_keys: FallbackKeys,
    /// Canonical protobuf of header(p), hashing to `checkpoint_comet_hash`; present exactly
    /// when p is above o.
    #[serde(with = "protobuf_serde_option")]
    pub header_p: Option<Bytes>,
    /// The set that signs p, in CometBFT order; present exactly when p is above o.
    pub validators_p: Option<Vec<(ConsensusKey, u64)>>,
    /// The set that signs p + 1, in CometBFT order; present exactly when p + 1 is above o + 2.
    pub validators_p1: Option<Vec<(ConsensusKey, u64)>>,
    /// EIP-1186 proof of the staking snapshot and missing-signer seat slots in p's post-state;
    /// present exactly when p is above o.
    pub staking_at_p: Option<AccountWitness>,
    /// Proof of the L2 SignalService proxy's implementation slot under S's state root; only for
    /// a switching batch whose parent is S. A real proof backend must verify it.
    pub start_signal_service_witness: Option<AccountWitness>,
    /// Proof of the `EtnaStaking` proxy's implementation slot under S's state root; present
    /// exactly when `start_signal_service_witness` is. A real proof backend must verify it.
    pub start_staking_witness: Option<AccountWitness>,
    /// Block/commit pairs in increasing height order; only execution blocks are published.
    pub blocks: Vec<CertifiedBlock>,
    /// Each block's L1 anchor, in block order.
    pub anchors: Vec<AnchorState>,
    /// Staking words read from each height in (p, h − 1], ascending.
    pub staking_reads: Vec<HeightReads>,
    /// Distinct fallback key lists used by decisions in [p, h − 1] above o, ascending by hash.
    pub fallback_key_lists: Vec<FallbackKeys>,
    /// Raw L1 headers, newest first, from the reference to the oldest consumed anchor.
    pub reference_headers: Vec<Bytes>,
    /// The V1 ABI landing input.
    #[serde(with = "crate::contracts::abi_serde")]
    pub input: LandInput,
    /// Cut leaves of each height strictly inside (p, h); empty for a single-block landing.
    pub leaves: Vec<B256>,
    /// Heights whose commits the proof verifies, ascending and ending at h: each x in (p, h)
    /// whose successor has another signing set.
    pub commit_heights: Vec<u64>,
    /// Sidecar and versioned blob hashes of the V6 payload.
    pub blobs: PreparedBlobs,
    /// Job identity: the V1 statement hash.
    pub statement_hash: B256,
}

/// Staking words read from one height H's post-state, verified under H's EL state root.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct HeightReads {
    /// The height H.
    pub height: u64,
    /// The candidate snapshot, 258 words in [`abci::staking::snapshot_slots`] order.
    pub values: Vec<U256>,
    /// Seat word of each validator missing from H + 1's LastCommit, in the CometBFT order of
    /// H's signing set.
    pub seat_words: Vec<(Address, U256)>,
}

/// Blob decoding bounds for [`PreparedBatch::verify_restored`], independent of operator limits.
#[cfg(test)]
const RESTORE_LIMITS: Limits = Limits {
    max_blocks: 100_000,
    max_blobs: 128,
    max_payload_bytes: 256 * 1024 * 1024,
    max_message_bytes: 256 * 1024 * 1024,
    max_decompressed_bytes: 256 * 1024 * 1024,
};

impl PreparedBatch {
    /// Hash of the reference header, the newest of `reference_headers`.
    pub fn reference_hash(&self) -> Result<B256> {
        let raw = self
            .reference_headers
            .first()
            .ok_or_else(|| LanderError::Safety("job has no L1 reference header".into()))?;
        RawL1Header::from_raw(raw.clone())
            .map(|header| header.hash())
            .map_err(|e| LanderError::Safety(format!("job reference header: {e}")))
    }

    /// Test oracle: rechecks a built batch against what its statement and signed transaction
    /// bind, plus the shape of the commit heights and the origin sets. Other proof witnesses are
    /// not re-derived.
    #[cfg(test)]
    pub(crate) fn verify_restored(&self) -> Result<()> {
        let u48 = |value: U256| {
            protocol_u48(value)
                .map_err(|_| LanderError::Journal("job ABI integer exceeds uint48".into()))
        };
        let parent = u48(self.input.parentHeight)?;
        let last = u48(self.input.lastHeight)?;
        for value in [self.input.l1ReferenceBlockNumber, self.input.forcedInclusionHead] {
            u48(value)?;
        }
        if parent != self.snapshot.checkpoint_height ||
            parent >= last ||
            self.blocks.len() as u64 != last - parent
        {
            return Err(LanderError::Journal("job has an invalid V1 interval".into()));
        }
        if self.leaves.len() as u64 != last - parent - 1 {
            return Err(LanderError::Journal("job cut leaf count differs from its interval".into()));
        }
        if self.commit_heights.last() != Some(&last) ||
            self.commit_heights.first().is_some_and(|first| *first <= parent) ||
            !self.commit_heights.is_sorted_by(|lower, higher| lower < higher)
        {
            return Err(LanderError::Journal(
                "job commit heights are not strictly ascending inside (p, h] ending at h".into(),
            ));
        }
        self.check_origin_sets().map_err(|reason| LanderError::Journal(format!("job {reason}")))?;
        if self.blocks.last().is_none_or(|pair| {
            B256::from_slice(pair.block.header.hash().as_bytes()) != self.input.lastCometHash
        }) {
            return Err(LanderError::Journal("job terminal Comet hash mismatch".into()));
        }
        let raw = self
            .reference_headers
            .first()
            .ok_or_else(|| LanderError::Journal("job has no L1 reference".into()))?;
        let reference = RawL1Header::from_raw(raw.clone())
            .map_err(|error| LanderError::Journal(format!("job reference: {error}")))?;
        if self.input.l1ReferenceBlockNumber != reference.number() {
            return Err(LanderError::Journal(
                "job L1 reference number differs from its reference header".into(),
            ));
        }
        if crate::statement::hash(
            &self.snapshot,
            &self.input,
            reference.hash(),
            &self.blobs.versioned_hashes,
            &self.leaves,
        ) != self.statement_hash
        {
            return Err(LanderError::Journal("job V1 statement identity mismatch".into()));
        }
        let payload = crate::blob::decode(self.blobs.sidecar.blobs(), &RESTORE_LIMITS)
            .map_err(|e| LanderError::Journal(format!("job blobs: {e}")))?;
        if payload.len() != self.blobs.payload_bytes {
            return Err(LanderError::Journal(
                "job blob payload length differs from its record".into(),
            ));
        }
        // Compressed bytes are not canonical, so compare the blocks the payload carries.
        let range = crate::codec::LandedRange {
            parent_height: parent,
            parent_hash: self.snapshot.checkpoint_hash,
            last_height: last,
            last_block_hash: self.input.lastBlockHash,
            last_state_root: self.input.lastStateRoot,
        };
        let published = crate::codec::decode_landed(&payload, &range)
            .map_err(|e| LanderError::Journal(format!("job block codec: {e}")))?;
        let expected = self
            .blocks
            .iter()
            .map(|pair| {
                crate::codec::PublishedBlock::try_from(pair)
                    .map_err(|e| LanderError::Journal(format!("job block pair: {e}")))
            })
            .collect::<Result<Vec<_>>>()?;
        if published != expected {
            return Err(LanderError::Journal("job blocks differ from bound blob payload".into()));
        }
        crate::blob::verify(&self.blobs)
    }

    /// Checks header(p) against p's Comet hash and the sets that sign p and p + 1 against its
    /// validator hashes, as the proof does. Returns the first contradiction.
    pub(crate) fn check_origin_sets(&self) -> std::result::Result<(), String> {
        let p = self.snapshot.checkpoint_height;
        let origin = self.snapshot.origin_height();
        let above = p > origin;
        if self.header_p.is_some() != above ||
            self.validators_p.is_some() != above ||
            self.validators_p1.is_some() != (p > origin.saturating_add(1))
        {
            return Err("header(p) or a set that signs p or p + 1 is carried where the proof \
                        does not take it, or missing where it does"
                .into());
        }
        let Some(raw) = &self.header_p else {
            return Ok(());
        };
        let decoded = RawHeader::decode(raw.as_ref())
            .map_err(|error| format!("header(p) is no CometBFT header protobuf: {error}"))?;
        if decoded.encode_to_vec().as_slice() != raw.as_ref() {
            return Err("header(p) is a noncanonical protobuf".into());
        }
        let header = tendermint::block::Header::try_from(decoded)
            .map_err(|error| format!("header(p) is no CometBFT header: {error}"))?;
        if B256::from_slice(header.hash().as_bytes()) != self.snapshot.checkpoint_comet_hash {
            return Err("header(p) does not hash to p's Comet hash".into());
        }
        let committed = |members: &[(ConsensusKey, u64)], carried: bool, expected, what| {
            let set = Validators::from_powers(members)
                .map_err(|error| format!("the set that signs {what} is no set: {error}"))?;
            if carried && set.members() != members {
                return Err(format!("the set that signs {what} is not in CometBFT order"));
            }
            if set.hash() != expected {
                return Err(format!("the set that signs {what} differs from header(p)'s"));
            }
            Ok(())
        };
        let at_p = self.validators_p.as_deref().expect("carried above the generation's start");
        committed(at_p, true, header.validators_hash, "p")?;
        match &self.validators_p1 {
            Some(at_p1) => committed(at_p1, true, header.next_validators_hash, "p + 1"),
            None => committed(
                &self.origin_fallback_keys.validator_set(),
                false,
                header.next_validators_hash,
                "p + 1",
            ),
        }
    }
}

/// [`rlp_serde`] for an optional witness: `null` when absent.
mod rlp_serde_option {
    use alloy_primitives::Bytes;
    use alloy_rlp::{Decodable, Encodable};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    /// Serializes a present witness as its RLP bytes.
    pub fn serialize<T: Encodable, S: Serializer>(
        value: &Option<T>,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        value.as_ref().map(|value| Bytes::from(alloy_rlp::encode(value))).serialize(serializer)
    }

    /// Requires canonical complete RLP for a present witness.
    pub fn deserialize<'de, T: Decodable + Encodable, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<Option<T>, D::Error> {
        Option::<Bytes>::deserialize(deserializer)?
            .map(|bytes| super::rlp_serde::decode_canonical(&bytes))
            .transpose()
    }
}

/// Canonical RLP serde for witness types that have no JSON form.
mod rlp_serde {
    use alloy_primitives::Bytes;
    use alloy_rlp::{Decodable, Encodable};
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    /// Serializes a witness as its RLP bytes.
    pub fn serialize<T: Encodable, S: Serializer>(
        value: &T,
        serializer: S,
    ) -> Result<S::Ok, S::Error> {
        Bytes::from(alloy_rlp::encode(value)).serialize(serializer)
    }

    /// Requires canonical complete RLP.
    pub fn deserialize<'de, T: Decodable + Encodable, D: Deserializer<'de>>(
        deserializer: D,
    ) -> Result<T, D::Error> {
        decode_canonical(&Bytes::deserialize(deserializer)?)
    }

    /// Decodes `bytes`, refusing trailing or noncanonical RLP.
    pub(super) fn decode_canonical<T: Decodable + Encodable, E: serde::de::Error>(
        bytes: &[u8],
    ) -> Result<T, E> {
        let value: T = alloy_rlp::decode_exact(bytes).map_err(E::custom)?;
        if alloy_rlp::encode(&value).as_slice() != bytes {
            return Err(E::custom("noncanonical witness RLP"));
        }
        Ok(value)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn prepared_statement_rejects_every_terminal_comet_bit_even_with_rebound_digest() {
        let request = crate::test_utils::runtime::request();
        request.batch.verify_restored().unwrap();
        let reference =
            abci::RawL1Header::from_raw(request.batch.reference_headers[0].clone()).unwrap();
        for bit in 0..256 {
            let mut changed = request.batch.clone();
            changed.input.lastCometHash[bit / 8] ^= 1 << (bit % 8);
            assert!(changed.verify_restored().is_err(), "stale digest bit {bit}");
            changed.statement_hash = crate::statement::hash(
                &changed.snapshot,
                &changed.input,
                reference.hash(),
                &changed.blobs.versioned_hashes,
                &changed.leaves,
            );
            assert!(changed.verify_restored().is_err(), "rebound digest bit {bit}");
        }
        let mut changed = request.batch.clone();
        changed.statement_hash = B256::ZERO;
        assert!(changed.verify_restored().is_err());
        let mut changed = request.batch;
        changed.input.lastCometHash = B256::ZERO;
        assert!(changed.verify_restored().is_err());
    }

    #[test]
    fn restore_rechecks_the_statement_shape_and_blob_binding_but_not_proof_witnesses() {
        use crate::test_utils::{
            consensus::fallback_keys,
            consensus_mpt::seed_key,
            runtime::{limits, rebind, request},
        };
        use alloy_eips::eip7594::BlobTransactionSidecarVariant;
        let original = request();
        original.batch.verify_restored().unwrap();
        let other = fallback_keys(&[seed_key(0x51)]);
        let mut witnesses = original.batch.clone();
        witnesses.anchors.clear();
        witnesses.p_anchor_witness = Some(witnesses.starting_inbox_witness.clone());
        witnesses.fallback_key_lists = vec![other.clone(), other];
        witnesses.staking_at_p = Some(witnesses.snapshot.inbox_witness.clone());
        witnesses.staking_reads = vec![HeightReads {
            height: 99,
            values: Vec::new(),
            seat_words: vec![(Address::ZERO, U256::MAX)],
        }];
        witnesses.verify_restored().unwrap();

        let reference =
            abci::RawL1Header::from_raw(original.batch.reference_headers[0].clone()).unwrap();
        let rebound = |batch: &mut PreparedBatch| {
            batch.statement_hash = crate::statement::hash(
                &batch.snapshot,
                &batch.input,
                reference.hash(),
                &batch.blobs.versioned_hashes,
                &batch.leaves,
            );
        };
        let mut cases: Vec<(&str, PreparedBatch)> = Vec::new();
        let mut batch = original.batch.clone();
        batch.statement_hash = B256::ZERO;
        cases.push(("statement", batch));
        let mut batch = original.batch.clone();
        batch.leaves.push(B256::ZERO);
        rebound(&mut batch);
        cases.push(("leaf", batch));
        let mut batch = original.batch.clone();
        batch.input.lastCometHash[0] ^= 1;
        rebound(&mut batch);
        cases.push(("Comet", batch));
        let mut batch = original.batch.clone();
        batch.input.l1ReferenceBlockNumber += U256::from(1);
        rebound(&mut batch);
        cases.push(("reference", batch));
        let mut first = original.clone();
        let payload = crate::codec::encode(&first.batch.blocks[..1], &limits()).unwrap();
        rebind(&mut first, &payload);
        cases.push(("exact landed checkpoint interval", first.batch));
        let mut batch = original.batch.clone();
        let BlobTransactionSidecarVariant::Eip4844(sidecar) = &mut batch.blobs.sidecar else {
            panic!("the runtime request carries an EIP-4844 sidecar");
        };
        sidecar.proofs[0][0] ^= 1;
        cases.push(("KZG", batch));
        // The statement binds no block count, so a rebound statement cannot hide a dropped block.
        let mut batch = original.batch.clone();
        batch.blocks.pop();
        rebound(&mut batch);
        cases.push(("invalid V1 interval", batch));
        let mut batch = original.batch.clone();
        batch.input.parentHeight = U256::from(1u64 << 48);
        cases.push(("uint48", batch));
        let mut batch = original.batch.clone();
        batch.reference_headers.clear();
        cases.push(("no L1 reference", batch));
        let mut batch = original.batch.clone();
        batch.blobs.payload_bytes += 1;
        cases.push(("payload length", batch));
        // h = 12.
        for heights in [vec![], vec![11], vec![12, 12], vec![6, 4, 12], vec![0, 12], vec![12, 13]] {
            let mut batch = original.batch.clone();
            batch.commit_heights = heights;
            cases.push(("commit heights", batch));
        }

        for (expected, batch) in cases {
            let error = batch.verify_restored().unwrap_err();
            assert!(matches!(error, LanderError::Journal(_)), "{expected}: {error}");
            assert!(error.to_string().contains(expected), "{expected}: {error}");
        }
    }

    /// The Etna start S, and the fork time.
    const S: u64 = 7;
    const FORK: u64 = 1_000;
    const SIGNAL_SERVICE_IMPLEMENTATION: Address = Address::repeat_byte(0x42);
    const STAKING_IMPLEMENTATION: Address = Address::repeat_byte(0x56);
    /// An account that is neither proxy.
    const OTHER_ACCOUNT: Address = Address::repeat_byte(0x43);

    fn implementation_word(address: Address) -> U256 {
        U256::from_be_bytes(address.into_word().0)
    }

    /// Switching chain parameters and a snapshot whose configuration hash commits them.
    fn switching() -> (abci::ChainParams, LandingSnapshot) {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 2);
        let mut params = fixture.params.clone();
        params.switch = Some(abci::SwitchConfig {
            unzen_inbox: Address::repeat_byte(0x41),
            fork_timestamp: FORK,
            signal_service_implementation: SIGNAL_SERVICE_IMPLEMENTATION,
            staking_implementation: STAKING_IMPLEMENTATION,
        });
        assert_eq!(fixture.snapshot.config_hash, params.config_hash());
        (params, fixture.snapshot.clone())
    }

    /// An L2 state whose accounts `words` each hold the paired word in the EIP-1967 slot.
    fn proxy_state(words: &[(Address, U256)]) -> crate::test_utils::consensus_mpt::State {
        crate::test_utils::consensus_mpt::State::new(
            words
                .iter()
                .map(|(account, word)| (*account, vec![(IMPLEMENTATION_SLOT, *word)]))
                .collect(),
        )
    }

    /// The header of S over the L2 state root `root`, one second before the fork.
    fn start_header(root: B256) -> Header {
        Header {
            number: S,
            parent_hash: B256::repeat_byte(6),
            state_root: root,
            timestamp: FORK - 1,
            ..Default::default()
        }
    }

    /// `snapshot` at the checkpoint S whose start record names `header`.
    fn at_s(snapshot: &LandingSnapshot, header: &Header) -> LandingSnapshot {
        let mut snapshot = snapshot.clone();
        snapshot.genesis.genesis_height = S;
        snapshot.genesis.genesis_hash = header.hash_slow();
        snapshot.genesis.genesis_state_root = header.state_root;
        snapshot.checkpoint_height = S;
        snapshot.checkpoint_hash = header.hash_slow();
        snapshot
    }

    fn assert_safety(result: Result<()>, expected: &str) {
        assert!(
            matches!(&result, Err(LanderError::Safety(reason)) if reason.contains(expected)),
            "{expected}: {result:?}"
        );
    }

    #[test]
    fn start_signal_service_witness_proves_the_built_in_implementation_at_s() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let state = |value: U256| {
            proxy_state(&[
                (proxy, value),
                (OTHER_ACCOUNT, value),
                (params.staking, implementation_word(STAKING_IMPLEMENTATION)),
            ])
        };
        let check = |snapshot: &LandingSnapshot,
                     header: &Header,
                     signal_service: Option<&AccountWitness>,
                     staking: Option<&AccountWitness>| {
            verify_start_witness(snapshot, header, &params, signal_service, staking)
        };

        let l2 = state(implementation_word(SIGNAL_SERVICE_IMPLEMENTATION));
        let header = start_header(l2.root);
        let snapshot = at_s(&snapshot, &header);
        let witness = l2.witness(proxy, &[IMPLEMENTATION_SLOT]);
        let staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
        check(&snapshot, &header, Some(&witness), Some(&staking)).unwrap();
        for (signal_service, staking) in
            [(None, Some(&staking)), (Some(&witness), None), (None, None)]
        {
            assert!(matches!(
                check(&snapshot, &header, signal_service, staking),
                Err(LanderError::Unavailable(_))
            ));
        }

        // Another implementation, or the built-in one with dirty address padding.
        for value in [
            implementation_word(Address::repeat_byte(0x44)),
            implementation_word(SIGNAL_SERVICE_IMPLEMENTATION) | (U256::from(1) << 160),
        ] {
            let other = state(value);
            let header = start_header(other.root);
            let witness = other.witness(proxy, &[IMPLEMENTATION_SLOT]);
            let staking = other.witness(params.staking, &[IMPLEMENTATION_SLOT]);
            assert_safety(
                check(&at_s(&snapshot, &header), &header, Some(&witness), Some(&staking)),
                "SignalService implementation differs from switch",
            );
        }

        for changed in [
            Header { number: S + 1, ..header.clone() },
            Header { parent_hash: B256::repeat_byte(9), ..header.clone() },
            Header { state_root: state(U256::from(1)).root, ..header.clone() },
        ] {
            assert_safety(
                check(&snapshot, &changed, Some(&witness), Some(&staking)),
                "contradicts the S header",
            );
        }
        let at_fork = Header { timestamp: FORK, ..header.clone() };
        assert_safety(
            check(&at_s(&snapshot, &at_fork), &at_fork, Some(&witness), Some(&staking)),
            "contradicts the S header",
        );
        // An S supplied below the Unzen tip: the start record holds the tip's hash, above S.
        let tip = Header { number: S + 1, parent_hash: header.hash_slow(), ..header.clone() };
        assert_safety(
            check(&at_s(&snapshot, &tip), &tip, Some(&witness), Some(&staking)),
            "contradicts the S header",
        );
        let foreign = l2.witness(OTHER_ACCOUNT, &[IMPLEMENTATION_SLOT]);
        assert_safety(
            check(&snapshot, &header, Some(&foreign), Some(&staking)),
            "SignalService witness proves another account",
        );

        let mut tampered = witness.clone();
        let mut node = tampered.account_proof[0].to_vec();
        node[3] ^= 1;
        tampered.account_proof[0] = node.into();
        let mut forged = witness.clone();
        forged.storage[0].value = implementation_word(Address::repeat_byte(0x44));
        let mut missing = witness.clone();
        missing.storage.clear();
        for malformed in [tampered, forged, missing] {
            assert_safety(
                check(&snapshot, &header, Some(&malformed), Some(&staking)),
                "SignalService implementation proof",
            );
        }

        let later = LandingSnapshot { checkpoint_height: S + 1, ..snapshot.clone() };
        let fresh = abci::ChainParams { switch: None, ..params.clone() };
        for (snapshot, params) in [(&later, &params), (&snapshot, &fresh)] {
            verify_start_witness(snapshot, &header, params, None, None).unwrap();
            for (signal_service, staking) in
                [(Some(&witness), None), (None, Some(&staking)), (Some(&witness), Some(&staking))]
            {
                assert_safety(
                    verify_start_witness(snapshot, &header, params, signal_service, staking),
                    "unexpected",
                );
            }
        }
    }

    #[test]
    fn start_wrong_staking_implementation_fails() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let signal_service = (proxy, implementation_word(SIGNAL_SERVICE_IMPLEMENTATION));
        let check = |words: &[(Address, U256)], forge: Option<U256>| {
            let l2 = proxy_state(words);
            let header = start_header(l2.root);
            let mut staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
            if let Some(value) = forge {
                staking.storage[0].value = value;
            }
            verify_start_witness(
                &at_s(&snapshot, &header),
                &header,
                &params,
                Some(&l2.witness(proxy, &[IMPLEMENTATION_SLOT])),
                Some(&staking),
            )
        };
        let built_in = implementation_word(STAKING_IMPLEMENTATION);
        check(&[signal_service, (params.staking, built_in)], None).unwrap();

        for value in [
            implementation_word(Address::repeat_byte(0x44)),
            implementation_word(SIGNAL_SERVICE_IMPLEMENTATION),
            built_in | (U256::from(1) << 160),
            U256::ZERO,
        ] {
            assert_safety(
                check(&[signal_service, (params.staking, value)], None),
                "EtnaStaking implementation differs from switch",
            );
        }
        assert_safety(check(&[signal_service], None), "EtnaStaking implementation proof");
        assert_safety(
            check(
                &[
                    signal_service,
                    (params.staking, implementation_word(Address::repeat_byte(0x44))),
                ],
                Some(built_in),
            ),
            "EtnaStaking implementation proof",
        );
    }

    #[test]
    fn start_staking_checked_at_the_config_hash_address() {
        let (params, snapshot) = switching();
        let proxy = abci::l2_signal_service_address(params.l2_chain_id);
        let built_in = implementation_word(STAKING_IMPLEMENTATION);
        let l2 = proxy_state(&[
            (proxy, implementation_word(SIGNAL_SERVICE_IMPLEMENTATION)),
            (params.staking, built_in),
            (OTHER_ACCOUNT, built_in),
        ]);
        let header = start_header(l2.root);
        let snapshot = at_s(&snapshot, &header);
        let signal_service = l2.witness(proxy, &[IMPLEMENTATION_SLOT]);
        let staking = l2.witness(params.staking, &[IMPLEMENTATION_SLOT]);
        let other = l2.witness(OTHER_ACCOUNT, &[IMPLEMENTATION_SLOT]);
        let check = |snapshot: &LandingSnapshot,
                     params: &abci::ChainParams,
                     staking: &AccountWitness| {
            verify_start_witness(snapshot, &header, params, Some(&signal_service), Some(staking))
        };
        check(&snapshot, &params, &staking).unwrap();
        for foreign in [&other, &signal_service] {
            assert_safety(
                check(&snapshot, &params, foreign),
                "EtnaStaking witness proves another account",
            );
        }

        let moved = abci::ChainParams { staking: OTHER_ACCOUNT, ..params.clone() };
        let error = check(&snapshot, &moved, &other).unwrap_err();
        let LanderError::Configuration(reason) = &error else { panic!("{error}") };
        assert!(reason.contains("configuration hash"), "{error}");
        let committed = LandingSnapshot { config_hash: moved.config_hash(), ..snapshot.clone() };
        check(&committed, &moved, &other).unwrap();
        assert_safety(
            check(&committed, &moved, &staking),
            "EtnaStaking witness proves another account",
        );
    }
}
