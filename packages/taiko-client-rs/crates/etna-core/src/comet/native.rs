//! Lossless stock CometBFT certificates and key-bearing block protobufs.
//!
//! Only the nodes the SDK cannot hold (65-byte signatures, native and foreign evidence keys)
//! are defined here.

use alloc::{
    string::{String, ToString},
    vec,
    vec::Vec,
};
use prost::Message;
use serde::{Deserialize, Serialize};
use tendermint::{
    Time, account,
    block::{Height, Id, Round},
};
use tendermint_proto::google::protobuf::Timestamp;
/// SDK protobuf certificate types; they hold 65-byte signatures as raw bytes.
pub use tendermint_proto::v0_38::types::{Commit as RawCommit, CommitSig as RawCommitSig};

/// Native signature bytes; cryptographic validity is checked against the authenticated key.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Signature(
    /// Exactly 65 bytes, never normalized.
    Vec<u8>,
);
impl Signature {
    /// Returns all 65 bytes, including the recovery identifier.
    pub fn as_bytes(&self) -> &[u8] {
        &self.0
    }
}
impl TryFrom<Vec<u8>> for Signature {
    /// Incorrect native signature width.
    type Error = String;
    /// Rejects any width but 65.
    fn try_from(bytes: Vec<u8>) -> Result<Self, Self::Error> {
        if bytes.len() != 65 {
            return Err("native signature must contain 65 bytes".into());
        }
        Ok(Self(bytes))
    }
}

/// One validator slot in the native precommit certificate.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CommitSig {
    /// No vote received; contributes no voting power.
    BlockIdFlagAbsent,
    /// Vote for this certificate's block identifier.
    BlockIdFlagCommit {
        /// Ethereum address of the consensus key.
        validator_address: account::Id,
        /// Vote timestamp; the Unix epoch is a valid value.
        timestamp: Time,
        /// Full native signature.
        signature: Option<Signature>,
    },
    /// Authenticated nil vote; contributes no block voting power.
    BlockIdFlagNil {
        /// Ethereum address of the consensus key.
        validator_address: account::Id,
        /// Vote timestamp.
        timestamp: Time,
        /// Full native signature.
        signature: Option<Signature>,
    },
}
impl CommitSig {
    /// Address of a present vote, irrespective of its block/nil flag.
    pub fn validator_address(&self) -> Option<account::Id> {
        match self {
            Self::BlockIdFlagAbsent => None,
            Self::BlockIdFlagCommit { validator_address, .. } |
            Self::BlockIdFlagNil { validator_address, .. } => Some(*validator_address),
        }
    }
}
impl TryFrom<RawCommitSig> for CommitSig {
    /// Malformed flag, address, timestamp or native signature width.
    type Error = String;
    /// Enforces the stock absent-slot shape.
    fn try_from(raw: RawCommitSig) -> Result<Self, Self::Error> {
        if raw.block_id_flag == 1 {
            if !raw.validator_address.is_empty() ||
                !raw.signature.is_empty() ||
                raw.timestamp != Some(zero_timestamp())
            {
                return Err("noncanonical absent commit slot".into());
            }
            return Ok(Self::BlockIdFlagAbsent);
        }
        let validator_address =
            raw.validator_address.try_into().map_err(|e: tendermint::Error| e.to_string())?;
        let timestamp = raw
            .timestamp
            .ok_or("missing vote timestamp")?
            .try_into()
            .map_err(|e: tendermint::Error| e.to_string())?;
        let signature = Some(raw.signature.try_into()?);
        match raw.block_id_flag {
            2 => Ok(Self::BlockIdFlagCommit { validator_address, timestamp, signature }),
            3 => Ok(Self::BlockIdFlagNil { validator_address, timestamp, signature }),
            _ => Err("invalid native commit flag".into()),
        }
    }
}
/// Go's zero time for an absent signature, distinct from a signed Unix-epoch timestamp.
fn zero_timestamp() -> Timestamp {
    Timestamp { seconds: -62135596800, nanos: 0 }
}
impl From<CommitSig> for RawCommitSig {
    /// Reconstructs the exact stock protobuf fields.
    fn from(sig: CommitSig) -> Self {
        let (flag, address, time, signature) = match sig {
            CommitSig::BlockIdFlagAbsent => {
                return Self {
                    block_id_flag: 1,
                    validator_address: vec![],
                    timestamp: Some(zero_timestamp()),
                    signature: vec![],
                }
            }
            CommitSig::BlockIdFlagCommit { validator_address, timestamp, signature } => {
                (2, validator_address, timestamp, signature)
            }
            CommitSig::BlockIdFlagNil { validator_address, timestamp, signature } => {
                (3, validator_address, timestamp, signature)
            }
        };
        Self {
            block_id_flag: flag,
            validator_address: address.as_bytes().to_vec(),
            timestamp: Some(time.into()),
            signature: signature.map(|s| s.0).unwrap_or_default(),
        }
    }
}

/// Native commit certificate.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(into = "RawCommit")]
pub struct Commit {
    /// Decided Comet height.
    pub height: Height,
    /// Consensus round.
    pub round: Round,
    /// Header hash and part-set commitment.
    pub block_id: Id,
    /// Slots as received; authentication must check them against the set order.
    pub signatures: Vec<CommitSig>,
}
impl<'de> Deserialize<'de> for Commit {
    /// Requires explicit timestamps: the SDK collapses the epoch and null.
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        let json = CommitJson::deserialize(deserializer)?;
        RawCommit {
            height: json.height,
            round: json.round,
            block_id: json.block_id,
            signatures: json
                .signatures
                .into_iter()
                .map(|sig| RawCommitSig {
                    block_id_flag: sig.block_id_flag,
                    validator_address: sig.validator_address,
                    timestamp: Some(sig.timestamp),
                    signature: sig.signature,
                })
                .collect(),
        }
        .try_into()
        .map_err(serde::de::Error::custom)
    }
}
/// Stock commit JSON with timestamp-preserving signatures.
#[derive(Deserialize)]
struct CommitJson {
    /// String-encoded height.
    #[serde(with = "tendermint_proto::serializers::from_str")]
    height: i64,
    /// Round.
    round: i32,
    /// Block ID.
    block_id: Option<tendermint_proto::v0_38::types::BlockId>,
    /// Slots; stock JSON may send null for an empty commit.
    #[serde(with = "tendermint_proto::serializers::nullable")]
    signatures: Vec<CommitSigJson>,
}

/// Stock signature JSON with a required timestamp.
#[derive(Deserialize)]
struct CommitSigJson {
    /// Absent, block or nil flag.
    block_id_flag: i32,
    /// Hex validator address.
    #[serde(with = "tendermint_proto::serializers::bytes::hexstring")]
    validator_address: Vec<u8>,
    /// RFC3339 timestamp; null and missing are errors.
    timestamp: Timestamp,
    /// Base64 signature, including the recovery byte.
    #[serde(with = "tendermint_proto::serializers::bytes::base64string")]
    signature: Vec<u8>,
}

impl TryFrom<RawCommit> for Commit {
    /// Invalid metadata or native signature slot.
    type Error = String;
    /// Converts the metadata and keeps each full signature.
    fn try_from(raw: RawCommit) -> Result<Self, Self::Error> {
        Ok(Self {
            height: raw.height.try_into().map_err(|e: tendermint::Error| e.to_string())?,
            round: raw.round.try_into().map_err(|e: tendermint::Error| e.to_string())?,
            block_id: raw
                .block_id
                .ok_or("missing commit block id")?
                .try_into()
                .map_err(|e: tendermint::Error| e.to_string())?,
            signatures: raw
                .signatures
                .into_iter()
                .map(TryInto::try_into)
                .collect::<Result<_, _>>()?,
        })
    }
}
impl From<Commit> for RawCommit {
    /// Produces the exact stock protobuf.
    fn from(commit: Commit) -> Self {
        Self {
            height: commit.height.into(),
            round: commit.round.into(),
            block_id: Some(commit.block_id.into()),
            signatures: commit.signatures.into_iter().map(Into::into).collect(),
        }
    }
}
impl Default for Commit {
    /// The empty last commit of a genesis block.
    fn default() -> Self {
        Self {
            height: 0u32.into(),
            round: Default::default(),
            block_id: Default::default(),
            signatures: vec![],
        }
    }
}

/// Structurally checked view of a block; authentication still needs the original `RawBlock`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Block {
    /// Header.
    pub header: tendermint::block::Header,
    /// Consensus transactions, holding one Etna envelope.
    pub data: Vec<Vec<u8>>,
    /// Previous height's certificate; absent at a generation's first height.
    pub last_commit: Option<Commit>,
}
impl TryFrom<RawBlock> for Block {
    /// Invalid stock header or last certificate.
    type Error = String;
    /// Drops evidence. Accepts an empty last commit at any height; body verification checks
    /// that the height allows it.
    fn try_from(raw: RawBlock) -> Result<Self, Self::Error> {
        let header: tendermint::block::Header = raw
            .header
            .ok_or("missing block header")?
            .try_into()
            .map_err(|e: tendermint::Error| e.to_string())?;
        let last_commit = if header.height.value() == 1 ||
            raw.last_commit.as_ref().is_none_or(|c| c == &RawCommit::from(Commit::default()))
        {
            if raw.last_commit.as_ref().is_some_and(|c| c != &RawCommit::from(Commit::default())) {
                return Err("nonempty genesis last commit".into());
            }
            None
        } else {
            Some(raw.last_commit.ok_or("missing last commit")?.try_into()?)
        };
        Ok(Self { header, data: raw.data.ok_or("missing block data")?.txs, last_commit })
    }
}

/// Lossless stock `ValidatorSet` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct ValidatorSet {
    #[prost(message, repeated, tag = "1")]
    /// Validators in their original order.
    pub validators: Vec<Validator>,
    #[prost(message, optional, tag = "2")]
    /// Proposer.
    pub proposer: Option<Validator>,
    #[prost(int64, tag = "3")]
    #[serde(with = "tendermint_proto::serializers::from_str", default)]
    #[serde(skip_serializing)]
    /// Total power; stock set JSON omits it.
    pub total_voting_power: i64,
}
/// Lossless stock `Validator` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct Validator {
    #[prost(bytes = "vec", tag = "1")]
    #[serde(with = "tendermint_proto::serializers::bytes::hexstring")]
    /// Validator address bytes.
    pub address: Vec<u8>,
    #[prost(message, optional, tag = "2")]
    /// Public key with its exact algorithm tag.
    pub pub_key: Option<PublicKey>,
    #[prost(int64, tag = "3")]
    #[serde(alias = "power", with = "tendermint_proto::serializers::from_str")]
    /// Voting power; evidence hashing must not normalize it.
    pub voting_power: i64,
    #[prost(int64, tag = "4")]
    #[serde(with = "tendermint_proto::serializers::from_str_allow_null")]
    #[serde(default)]
    /// Proposer priority.
    pub proposer_priority: i64,
}
/// Lossless stock `LightBlock` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct LightBlock {
    #[prost(message, optional, tag = "1")]
    /// Header and raw commit.
    pub signed_header: Option<tendermint_proto::v0_38::types::SignedHeader>,
    #[prost(message, optional, tag = "2")]
    /// Conflicting validator set.
    pub validator_set: Option<ValidatorSet>,
}
/// Lossless stock `LightClientAttackEvidence` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct LightClientAttackEvidence {
    #[prost(message, optional, tag = "1")]
    /// Conflicting light block; its encoding enters evidence hashes.
    pub conflicting_block: Option<LightBlock>,
    #[prost(int64, tag = "2")]
    #[serde(with = "tendermint_proto::serializers::from_str")]
    /// Common ancestor height.
    pub common_height: i64,
    #[prost(message, repeated, tag = "3")]
    /// Accused validators.
    pub byzantine_validators: Vec<Validator>,
    #[prost(int64, tag = "4")]
    #[serde(with = "tendermint_proto::serializers::from_str")]
    /// Reported total power; hashing must preserve it exactly.
    pub total_voting_power: i64,
    #[prost(message, optional, tag = "5")]
    /// Evidence time, including Go zero and the Unix epoch.
    pub timestamp: Option<tendermint_proto::google::protobuf::Timestamp>,
}
/// Lossless stock `EvidenceList` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct EvidenceList {
    #[prost(message, repeated, tag = "1")]
    #[serde(with = "tendermint_proto::serializers::nullable")]
    /// Evidence in order.
    pub evidence: Vec<Evidence>,
}
/// Lossless stock `Block` wire node with native key support.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
pub struct RawBlock {
    #[prost(message, optional, tag = "1")]
    /// Header.
    pub header: Option<tendermint_proto::v0_38::types::Header>,
    #[prost(message, optional, tag = "2")]
    /// Consensus transactions.
    pub data: Option<tendermint_proto::v0_38::types::Data>,
    #[prost(message, optional, tag = "3")]
    /// Evidence; never publish it as execution DA.
    pub evidence: Option<EvidenceList>,
    #[prost(message, optional, tag = "4")]
    /// Previous certificate, raw.
    pub last_commit: Option<RawCommit>,
}

/// Stock `Evidence` wire node.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
#[serde(transparent)]
pub struct Evidence {
    /// The concrete evidence.
    #[prost(oneof = "evidence::Sum", tags = "1, 2")]
    pub sum: Option<evidence::Sum>,
}
/// Evidence variants; only the light-client subtree differs from the SDK.
pub mod evidence {
    /// Stock evidence oneof.
    #[derive(Clone, PartialEq, prost::Oneof, serde::Serialize, serde::Deserialize)]
    #[serde(tag = "type", content = "value")]
    pub enum Sum {
        /// Duplicate-vote evidence.
        #[prost(message, tag = "1")]
        #[serde(rename = "tendermint/DuplicateVoteEvidence")]
        DuplicateVoteEvidence(tendermint_proto::v0_38::types::DuplicateVoteEvidence),
        /// Light-client attack evidence.
        #[prost(message, tag = "2")]
        #[serde(rename = "tendermint/LightClientAttackEvidence")]
        LightClientAttackEvidence(super::LightClientAttackEvidence),
    }
}
/// Opaque evidence key of any stock algorithm; not validated as an Etna committee key.
#[derive(Clone, PartialEq, Message, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PublicKey {
    /// The key and its algorithm tag.
    #[prost(oneof = "public_key::Sum", tags = "1, 2, 3, 4, 5")]
    pub sum: Option<public_key::Sum>,
}
/// Stock key tags, kept so foreign evidence round-trips.
pub mod public_key {
    use alloc::vec::Vec;
    /// Stock key oneof.
    #[derive(Clone, PartialEq, prost::Oneof, serde::Serialize, serde::Deserialize)]
    #[serde(tag = "type", content = "value")]
    pub enum Sum {
        /// Ed25519 key.
        #[prost(bytes, tag = "1")]
        #[serde(
            rename = "tendermint/PubKeyEd25519",
            with = "tendermint_proto::serializers::bytes::base64string"
        )]
        Ed25519(Vec<u8>),
        /// Generic secp256k1 key.
        #[prost(bytes, tag = "2")]
        #[serde(
            rename = "tendermint/PubKeySecp256k1",
            with = "tendermint_proto::serializers::bytes::base64string"
        )]
        Secp256k1(Vec<u8>),
        /// BLS12-381 key.
        #[prost(bytes, tag = "3")]
        #[serde(
            rename = "cometbft/PubKeyBls12_381",
            with = "tendermint_proto::serializers::bytes::base64string"
        )]
        Bls12381(Vec<u8>),
        /// ML-DSA-65 key.
        #[prost(bytes, tag = "4")]
        #[serde(
            rename = "cometbft/PubKeyMlDsa65",
            with = "tendermint_proto::serializers::bytes::base64string"
        )]
        MlDsa65(Vec<u8>),
        /// Native secp256k1eth key; a valid Etna key is 33 compressed SEC1 bytes.
        #[prost(bytes, tag = "5")]
        #[serde(
            rename = "tendermint/PubKeySecp256k1eth",
            with = "tendermint_proto::serializers::bytes::base64string"
        )]
        Secp256k1eth(Vec<u8>),
    }
}
