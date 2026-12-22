//! Commit-certificate, body-commitment and ancestry checks.
use super::{
    codec::CodecError,
    native::{Block, Commit, CommitSig, RawBlock, evidence::Sum as RawEvidence},
};
use alloc::{collections::BTreeSet, format, string::String, vec::Vec};
use prost::Message;
use sha2::{Digest, Sha256};
use tendermint::{
    Hash, Vote,
    vote::{CanonicalVote, Type},
};
use tendermint_proto::{
    Protobuf,
    v0_38::types::{CanonicalVote as RawVote, CommitSig as RawCommitSig},
};

/// A certificate or body check failure.
#[derive(Debug, thiserror::Error)]
pub enum BftError {
    /// Invalid certificate.
    #[error("invalid CometBFT certificate: {0}")]
    Certificate(String),
    /// The body or ancestry differs from what the header commits.
    #[error("CometBFT {0} commitment mismatch")]
    Commitment(&'static str),
    /// Non-canonical block protobuf.
    #[error(transparent)]
    Codec(#[from] CodecError),
    /// The block does not hold exactly one transaction.
    #[error("expected exactly one Etna transaction, got {0}")]
    TransactionCount(usize),
    /// The encoding is empty or has more than `u32::MAX` parts.
    #[error("invalid native block part-set length")]
    PartSetLength,
}

/// A block, its original protobuf and its commit certificate.
#[derive(Clone, Copy)]
pub struct CertifiedBlockRef<'a> {
    /// Decoded block.
    pub block: &'a Block,
    /// Original protobuf; evidence is committed from these bytes.
    pub raw_block: &'a [u8],
    /// The block's own certificate.
    pub commit: &'a Commit,
}

/// The `sha2` SHA-256 behind the SDK's hashing traits, so the guest needs no SDK crypto.
#[derive(Default)]
struct NativeSha256(
    /// Hasher state.
    Sha256,
);
impl tendermint::merkle::MerkleHash for NativeSha256 {
    /// Stock empty root.
    fn empty_hash(&mut self) -> [u8; 32] {
        tendermint::merkle::MerkleHash::empty_hash(&mut self.0)
    }
    /// Stock leaf hash.
    fn leaf_hash(&mut self, bytes: &[u8]) -> [u8; 32] {
        tendermint::merkle::MerkleHash::leaf_hash(&mut self.0, bytes)
    }
    /// Stock inner-node hash.
    fn inner_hash(&mut self, left: [u8; 32], right: [u8; 32]) -> [u8; 32] {
        tendermint::merkle::MerkleHash::inner_hash(&mut self.0, left, right)
    }
}
impl tendermint::crypto::Sha256 for NativeSha256 {
    /// SHA-256 of `data`.
    fn digest(data: impl AsRef<[u8]>) -> [u8; 32] {
        <Sha256 as Digest>::digest(data).into()
    }
}

/// The stock header hash.
pub fn header_hash(header: &tendermint::block::Header) -> Hash {
    header.hash_with::<NativeSha256>()
}

/// Verifies `commit` against `validators`, which must match the header's validators hash. The
/// caller must authorize the set for this height and generation; any commit for the block's ID
/// serves, such as its successor's LastCommit.
pub fn verify_native_commit(
    commit: &Commit,
    header: &tendermint::block::Header,
    validators: &super::validators::Validators,
    chain_id: &str,
) -> Result<(), BftError> {
    if header.version.app != super::APP_VERSION {
        return Err(BftError::Certificate("unsupported Etna APP_VERSION".into()));
    }
    if header.chain_id.as_str() != chain_id || commit.height != header.height {
        return Err(BftError::Certificate("chain id or commit height mismatch".into()));
    }
    if commit.block_id.hash != header_hash(header) ||
        commit.block_id.part_set_header.total == 0 ||
        commit.block_id.part_set_header.hash == Hash::None
    {
        return Err(BftError::Certificate("commit block id mismatch or empty part set".into()));
    }
    if commit.signatures.len() != validators.validators().len() {
        return Err(BftError::Certificate("signature slots differ from validator count".into()));
    }
    if header.validators_hash != validators.hash() {
        return Err(BftError::Commitment("validator set"));
    }
    let mut signed_power = 0u128;
    let mut seen = BTreeSet::new();
    for (index, (sig, validator)) in
        commit.signatures.iter().zip(validators.validators()).enumerate()
    {
        let (address, timestamp, signature, is_commit) = match sig {
            CommitSig::BlockIdFlagAbsent => continue,
            CommitSig::BlockIdFlagCommit { validator_address, timestamp, signature } => {
                (*validator_address, *timestamp, signature.as_ref(), true)
            }
            CommitSig::BlockIdFlagNil { validator_address, timestamp, signature } => {
                (*validator_address, *timestamp, signature.as_ref(), false)
            }
        };
        if !seen.insert(address) || address != validator.address {
            return Err(BftError::Certificate(
                "duplicate signer or incorrect validator slot".into(),
            ));
        }
        let signature =
            signature.ok_or_else(|| BftError::Certificate("missing signature".into()))?;
        let vote = Vote {
            vote_type: Type::Precommit,
            height: commit.height,
            round: commit.round,
            block_id: is_commit.then_some(commit.block_id),
            timestamp: Some(timestamp),
            validator_address: address,
            validator_index: u32::try_from(index)
                .map_err(|_| BftError::Certificate("validator index overflow".into()))?
                .try_into()
                .map_err(|e| BftError::Certificate(format!("validator index: {e}")))?,
            signature: None,
            extension: Vec::new(),
            extension_signature: None,
        };
        let chain_id =
            chain_id.parse().map_err(|e| BftError::Certificate(format!("chain id: {e}")))?;
        let sign_bytes =
            Protobuf::<RawVote>::encode_length_delimited_vec(CanonicalVote::new(vote, chain_id));
        if !validator.pub_key.verify_signature(&sign_bytes, signature.as_bytes()) {
            return Err(BftError::Certificate(
                "native secp256k1eth signature verification failed".into(),
            ));
        }
        if is_commit {
            signed_power += u128::from(validator.power());
        }
    }
    let total = u128::from(validators.total_voting_power());
    if signed_power * 3 <= total * 2 {
        return Err(BftError::Certificate(format!(
            "insufficient commit power {signed_power}/{total}; require strictly more than 2/3"
        )));
    }
    Ok(())
}

/// Tendermint's simple Merkle root.
fn merkle<T: AsRef<[u8]>>(items: &[T]) -> Hash {
    Hash::Sha256(tendermint::merkle::simple_hash_from_byte_vectors::<sha2::Sha256>(items))
}

/// CometBFT `Data.Hash`: the simple Merkle root of the transactions' SHA-256 hashes.
pub fn data_hash(txs: &[Vec<u8>]) -> Hash {
    merkle(&txs.iter().map(|tx| Sha256::digest(tx).to_vec()).collect::<Vec<_>>())
}

/// CometBFT `Commit.Hash`.
pub fn commit_hash(commit: &Commit) -> Hash {
    merkle(
        &commit
            .signatures
            .iter()
            .cloned()
            .map(|s| RawCommitSig::from(s).encode_to_vec())
            .collect::<Vec<_>>(),
    )
}

/// The 64-KiB part-set header of the original block protobuf. Never rebuild the block through
/// the SDK domain types, which rewrite evidence. Callers must bound untrusted input size.
pub fn block_parts(block: &RawBlock) -> Result<tendermint::block::parts::Header, BftError> {
    block_parts_from_bytes(&block.encode_to_vec())
}

/// Hash borrowed parts of the exact canonical protobuf, including any original evidence.
fn block_parts_from_bytes(bytes: &[u8]) -> Result<tendermint::block::parts::Header, BftError> {
    if bytes.is_empty() {
        return Err(BftError::PartSetLength);
    }
    let parts = bytes.chunks(65_536).collect::<Vec<_>>();
    tendermint::block::parts::Header::new(
        u32::try_from(parts.len()).map_err(|_| BftError::PartSetLength)?,
        merkle(&parts),
    )
    .map_err(|_| BftError::PartSetLength)
}

/// Decode canonical block bytes once and perform the same body checks as
/// [`verify_body_at_origin`]. Both returned views come from the supplied bytes.
/// Callers must bound the input size and verify the certificate separately with
/// [`verify_native_commit`] against the authorized validator set.
pub fn decode_and_verify_body_at_origin(
    raw_block: &[u8],
    commit: &Commit,
    expected_height: u64,
    origin_height: u64,
) -> Result<(RawBlock, Block), BftError> {
    let (raw, block) = super::codec::decode_canonical_block(raw_block)?;
    let (first_height, _) = check_body_header(&block, expected_height, origin_height)?;
    let pair = CertifiedBlockRef { block: &block, raw_block, commit };
    verify_canonical_body(pair, &raw, first_height)?;
    Ok((raw, block))
}

/// Checks the body against the header's commitments and returns its one transaction. The last
/// commit must be empty at origin + 1 and present after it. A certificate signs only the
/// header, so landed blocks need this too. `app_hash` is not checked (PROOF-6.2-42).
pub fn verify_body_at_origin<'a>(
    pair: CertifiedBlockRef<'a>,
    expected_height: u64,
    origin_height: u64,
) -> Result<&'a [u8], BftError> {
    let (first_height, transaction) =
        check_body_header(pair.block, expected_height, origin_height)?;
    let raw = super::codec::checked_block_proto(pair.raw_block, pair.block)?;
    verify_canonical_body(pair, &raw, first_height)?;
    Ok(transaction)
}

/// Check the height and sole transaction before hashing an untrusted list.
/// Return the first height of the generation and the committed envelope.
fn check_body_header(
    block: &Block,
    expected_height: u64,
    origin_height: u64,
) -> Result<(u64, &[u8]), BftError> {
    if block.header.height.value() != expected_height {
        return Err(BftError::Certificate("requested block height mismatch".into()));
    }
    let first_height = origin_height
        .checked_add(1)
        .filter(|height| *height <= expected_height)
        .ok_or(BftError::Commitment("generation origin"))?;
    let [transaction] = block.data.as_slice() else {
        return Err(BftError::TransactionCount(block.data.len()));
    };
    if block.header.data_hash != Some(data_hash(&block.data)) {
        return Err(BftError::Commitment("data"));
    }
    if block.header.evidence_hash.is_none() {
        return Err(BftError::Commitment("evidence"));
    }
    Ok((first_height, transaction))
}

/// Check the remaining commitments once both views are bound to the same canonical bytes.
fn verify_canonical_body(
    pair: CertifiedBlockRef<'_>,
    raw: &RawBlock,
    first_height: u64,
) -> Result<(), BftError> {
    let block = pair.block;
    let expected_height = block.header.height.value();
    let evidence = raw
        .evidence
        .as_ref()
        .into_iter()
        .flat_map(|list| &list.evidence)
        .map(|e| {
            // EvidenceList.Hash uses each concrete evidence's Bytes(), not the Evidence oneof.
            match e.sum.as_ref() {
                Some(RawEvidence::DuplicateVoteEvidence(e)) => Ok(e.encode_to_vec()),
                Some(RawEvidence::LightClientAttackEvidence(e)) => Ok(e.encode_to_vec()),
                None => Err(BftError::Certificate("missing evidence subtype".into())),
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    if block.header.evidence_hash != Some(merkle(&evidence)) {
        return Err(BftError::Commitment("evidence"));
    }
    if pair.commit.block_id.part_set_header != block_parts_from_bytes(pair.raw_block)? {
        return Err(BftError::Commitment("block part set"));
    }
    match &block.last_commit {
        None if expected_height == first_height => {
            if block.header.last_commit_hash != Some(merkle::<&[u8]>(&[])) ||
                block.header.last_block_id.is_some()
            {
                return Err(BftError::Commitment("genesis last commit"));
            }
        }
        Some(last) => {
            if expected_height.checked_sub(1) != Some(last.height.value()) ||
                block.header.last_block_id != Some(last.block_id) ||
                block.header.last_commit_hash != Some(commit_hash(last))
            {
                return Err(BftError::Commitment("last commit"));
            }
        }
        None => return Err(BftError::Commitment("missing last commit")),
    }
    // Check the committed body before reporting forbidden generation-start ancestry.
    if expected_height == first_height && block.last_commit.is_some() {
        return Err(BftError::Commitment("missing or conflicting previous block/commit"));
    }
    Ok(())
}

/// [`verify_structure_at_origin`] with origin 0. Does not verify the certificate.
pub fn verify_structure<'a>(
    pair: CertifiedBlockRef<'a>,
    previous: Option<CertifiedBlockRef<'_>>,
    expected_height: u64,
) -> Result<&'a [u8], BftError> {
    verify_structure_at_origin(pair, previous, expected_height, 0)
}

/// [`verify_body_at_origin`], plus the link to `previous`, which is absent only at origin + 1.
pub fn verify_structure_at_origin<'a>(
    pair: CertifiedBlockRef<'a>,
    previous: Option<CertifiedBlockRef<'_>>,
    expected_height: u64,
    origin_height: u64,
) -> Result<&'a [u8], BftError> {
    let envelope = verify_body_at_origin(pair, expected_height, origin_height)?;
    match (&pair.block.last_commit, previous) {
        (None, None) => {}
        (Some(last), Some(previous)) if last.block_id == previous.commit.block_id => {}
        _ => return Err(BftError::Commitment("missing or conflicting previous block/commit")),
    }
    Ok(envelope)
}
