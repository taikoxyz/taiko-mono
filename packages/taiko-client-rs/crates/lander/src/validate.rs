//! Pure certificate, CometBFT body-commitment and Etna envelope validation.

use std::collections::BTreeSet;

use abci::{
    AnchorState, ChainParams, EtnaEnvelope, GenesisRecord, ParentInfo, app::ChainContext, rules,
    valstate::ValEntry,
};
use alloy_primitives::{Address, B256};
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

use crate::{
    committee::Validators,
    native::{Commit, CommitSig, RawBlock, evidence::Sum as RawEvidence},
    types::CertifiedBlock,
};

/// A certificate or block is inconsistent with authenticated consensus context.
#[derive(Debug, thiserror::Error)]
pub enum ValidationError {
    /// The source certificate is malformed or cannot authenticate the claimed block.
    #[error("invalid CometBFT certificate: {0}")]
    Certificate(String),
    /// One committed body hash disagrees with its contents.
    #[error("CometBFT {0} commitment mismatch")]
    Commitment(&'static str),
    /// Authenticated content selects a ruleset this software cannot interpret yet.
    #[error("ruleset {rules} is unsupported; upgrade the lander to continue")]
    UnsupportedRuleset {
        /// Monotonically assigned protocol ruleset selected by the block's own anchor.
        rules: u64,
    },
    /// An Etna envelope is malformed or violates witness/schedule/header rules.
    #[error("invalid Etna block: {0}")]
    Etna(String),
}

/// Validated execution and witness facts of one certified block.
#[derive(Clone, Debug)]
pub struct BlockFacts {
    /// Exact decoded envelope, without rewriting its transaction bytes.
    pub envelope: EtnaEnvelope,
    /// The block's own anchor, independently of a later landing reference.
    pub anchor: AnchorState,
    /// Parent facts to consume when validating the next execution header.
    pub parent: ParentInfo,
    /// Provisional pure-rule decision for the parent's queue cursor. `NeedsSkip` requires
    /// asynchronous Engine checking before the lander may authenticate cursor advancement;
    /// the current dummy proof does not independently establish guest execution.
    pub forced: abci::forced::ForcedDecision,
    /// Consensus-derived singleton attributes, authenticated before asynchronous checking.
    pub expected: rules::ExpectedHeader,
}

/// Authenticate canonical precommits with distinct signers and strict `> 2/3` signed power.
///
/// The timestamp, round, block id, height and chain id all enter CometBFT's canonical
/// length-delimited vote sign bytes. Nil votes are verified but contribute no block power.
/// Absent slots contribute no power. Signatures must follow the authenticated validator order.
/// Native stock secp256k1eth verification enforces low-S recoverable signatures and authorized
/// Ethereum addresses; every future proof guest must preserve these exact checks. The header's
/// `validators_hash` must commit `validators`.
pub fn verify_commit(
    commit: &Commit,
    header: &tendermint::block::Header,
    validators: &Validators,
    chain_id: &str,
) -> Result<(), ValidationError> {
    if header.version.app != abci::app::APP_VERSION {
        return Err(ValidationError::Certificate("unsupported Etna APP_VERSION".into()));
    }
    if header.chain_id.as_str() != chain_id || commit.height != header.height {
        return Err(ValidationError::Certificate("chain id or commit height mismatch".into()));
    }
    if commit.block_id.hash != header.hash() ||
        commit.block_id.part_set_header.total == 0 ||
        commit.block_id.part_set_header.hash == Hash::None
    {
        return Err(ValidationError::Certificate(
            "commit block id mismatch or empty part set".into(),
        ));
    }
    if commit.signatures.len() != validators.validators().len() {
        return Err(ValidationError::Certificate(
            "signature slots differ from validator count".into(),
        ));
    }
    if header.validators_hash != validators.hash() {
        return Err(ValidationError::Commitment("validator set"));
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
            return Err(ValidationError::Certificate(
                "duplicate signer or incorrect validator slot".into(),
            ));
        }
        let signature =
            signature.ok_or_else(|| ValidationError::Certificate("missing signature".into()))?;
        let vote = Vote {
            vote_type: Type::Precommit,
            height: commit.height,
            round: commit.round,
            block_id: is_commit.then_some(commit.block_id),
            timestamp: Some(timestamp),
            validator_address: address,
            validator_index: u32::try_from(index)
                .map_err(|_| ValidationError::Certificate("validator index overflow".into()))?
                .try_into()
                .map_err(|e| ValidationError::Certificate(format!("validator index: {e}")))?,
            signature: None,
            extension: Vec::new(),
            extension_signature: None,
        };
        let chain_id =
            chain_id.parse().map_err(|e| ValidationError::Certificate(format!("chain id: {e}")))?;
        let sign_bytes =
            Protobuf::<RawVote>::encode_length_delimited_vec(CanonicalVote::new(vote, chain_id));
        if !validator.pub_key.verify_signature(&sign_bytes, signature.as_bytes()) {
            return Err(ValidationError::Certificate(
                "native secp256k1eth signature verification failed".into(),
            ));
        }
        if is_commit {
            signed_power += u128::from(validator.power());
        }
    }
    let total = u128::from(validators.total_voting_power());
    if signed_power * 3 <= total * 2 {
        return Err(ValidationError::Certificate(format!(
            "insufficient commit power {signed_power}/{total}; require strictly more than 2/3"
        )));
    }
    Ok(())
}

/// CometBFT's simple Merkle root of byte slices, including the SHA-256 empty root.
fn merkle(items: &[Vec<u8>]) -> Hash {
    Hash::Sha256(tendermint::merkle::simple_hash_from_byte_vectors::<
        tendermint::crypto::default::Sha256,
    >(items))
}

/// CometBFT `Data.Hash`: the simple Merkle root of the transactions' SHA-256 hashes.
pub fn data_hash(txs: &[Vec<u8>]) -> Hash {
    merkle(&txs.iter().map(|tx| Sha256::digest(tx).to_vec()).collect::<Vec<_>>())
}

/// Commit hash binds the signature protobufs, as CometBFT `Commit.Hash` does.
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

/// Stock CometBFT's 64-KiB part commitment over the original block protobuf.
///
/// Never reconstruct this witness through the `tendermint` crate's domain adapter: that adapter
/// changes evidence powers, nil vote block ids and nested light-client validator set encodings.
pub fn block_parts(block: &RawBlock) -> tendermint::block::parts::Header {
    let bytes = block.encode_to_vec();
    let parts = bytes.chunks(65_536).map(<[u8]>::to_vec).collect::<Vec<_>>();
    tendermint::block::parts::Header::new(
        u32::try_from(parts.len()).expect("bounded block has at most u32::MAX parts"),
        merkle(&parts),
    )
    .expect("nonempty protobuf block yields a nonempty SHA-256 part set")
}

/// [`verify_body_at_origin`] for generation zero, whose fixed origin is height 0.
#[cfg(test)]
pub fn verify_body(
    pair: &CertifiedBlock,
    expected_height: u64,
    parent_el_hash: B256,
) -> Result<EtnaEnvelope, ValidationError> {
    verify_body_at_origin(pair, expected_height, parent_el_hash, 0)
}

/// Recomputes every CometBFT body commitment and checks its decoded EL height/parent link;
/// empty consensus ancestry is permitted only at the fixed origin + 1.
///
/// This is also necessary for an already-landed checkpoint: a genuine certificate signs the
/// header's roots, not an arbitrary body an RPC response happens to return beside it.
pub fn verify_body_at_origin(
    pair: &CertifiedBlock,
    expected_height: u64,
    parent_el_hash: B256,
    origin_height: u64,
) -> Result<EtnaEnvelope, ValidationError> {
    let block = &pair.block;
    if block.header.height.value() != expected_height {
        return Err(ValidationError::Certificate("requested block height mismatch".into()));
    }
    if block.header.data_hash != Some(data_hash(&block.data)) {
        return Err(ValidationError::Commitment("data"));
    }
    if block.header.evidence_hash.is_none() {
        return Err(ValidationError::Commitment("evidence"));
    }
    let raw = pair.block_proto().map_err(|e| ValidationError::Certificate(e.to_string()))?;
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
                None => Err(ValidationError::Certificate("missing evidence subtype".into())),
            }
        })
        .collect::<Result<Vec<_>, _>>()?;
    if block.header.evidence_hash != Some(merkle(&evidence)) {
        return Err(ValidationError::Commitment("evidence"));
    }
    if pair.commit.block_id.part_set_header != block_parts(&raw) {
        return Err(ValidationError::Commitment("block part set"));
    }
    match &block.last_commit {
        None if origin_height.checked_add(1) == Some(expected_height) => {
            if block.header.last_commit_hash != Some(merkle(&[])) ||
                block.header.last_block_id.is_some()
            {
                return Err(ValidationError::Commitment("genesis last commit"));
            }
        }
        Some(last) if expected_height > 1 => {
            if expected_height.checked_sub(1) != Some(last.height.value()) ||
                block.header.last_block_id != Some(last.block_id) ||
                block.header.last_commit_hash != Some(commit_hash(last))
            {
                return Err(ValidationError::Commitment("last commit"));
            }
        }
        _ => return Err(ValidationError::Commitment("missing last commit")),
    }
    let transactions =
        block.data.iter().cloned().map(alloy_primitives::Bytes::from).collect::<Vec<_>>();
    let envelope =
        abci::single_envelope(&transactions).map_err(|e| ValidationError::Etna(e.to_string()))?;
    let header = &envelope.block.header;
    if header.number != expected_height || header.parent_hash != parent_el_hash {
        return Err(ValidationError::Etna("execution height / parent hash mismatch".into()));
    }
    Ok(envelope)
}

/// Verifies one body's commitments plus its BFT ancestry against the preceding certificate.
///
/// A previous pair may be absent only at height one. Certificate verification remains a
/// separate operation using the independently authenticated signing set.
pub fn verify_structure(
    pair: &CertifiedBlock,
    previous: Option<&CertifiedBlock>,
    expected_height: u64,
    parent_el_hash: B256,
) -> Result<EtnaEnvelope, ValidationError> {
    verify_structure_at_origin(pair, previous, expected_height, parent_el_hash, 0)
}

/// Verifies BFT ancestry with an empty LastCommit only at the authenticated generation start.
pub fn verify_structure_at_origin(
    pair: &CertifiedBlock,
    previous: Option<&CertifiedBlock>,
    expected_height: u64,
    parent_el_hash: B256,
    origin_height: u64,
) -> Result<EtnaEnvelope, ValidationError> {
    let envelope = verify_body_at_origin(pair, expected_height, parent_el_hash, origin_height)?;
    match (&pair.block.last_commit, previous) {
        (None, None) if origin_height.checked_add(1) == Some(expected_height) => {}
        (Some(last), Some(previous)) if last.block_id == previous.commit.block_id => {}
        _ => {
            return Err(ValidationError::Commitment("missing or conflicting previous block/commit"))
        }
    }
    Ok(envelope)
}

/// Authenticated context of one certified block for [`verify_envelope`].
#[derive(Clone, Copy)]
pub struct EnvelopeContext<'a> {
    /// Whole seconds of the CometBFT block timestamp.
    pub bft_time_secs: u64,
    /// Original proposer from the certified CometBFT block header.
    pub proposer: tendermint::account::Id,
    /// The set that signs the block, in CometBFT order.
    pub signers: &'a [ValEntry],
    /// The set that signs the parent, in CometBFT order: the validators the block's LastCommit
    /// lists. Empty at a generation's first block, which has no LastCommit.
    pub parent_signers: &'a [ValEntry],
    /// The `missBitmap` the block's LastCommit gives ([`missing_validators`]) with the
    /// key-to-seat words of the parent's post-state; 0 at a generation's first block.
    pub miss_bitmap: u128,
    /// Execution facts of the authenticated parent.
    pub parent: &'a ParentInfo,
    /// Exact historic anchor consumed by that parent.
    pub parent_anchor: &'a AnchorState,
    /// Authenticated recovery generation.
    pub generation: u64,
    /// Fixed independently authenticated generation origin.
    pub recovery: Option<&'a abci::recovery::RecoveryOrigin>,
    /// Authenticated genesis record of the Inbox: the start write, generation 0's origin height
    /// and anchor floor.
    pub genesis: &'a GenesisRecord,
    /// The forced inclusion delay and `maxAnchorAge` of the generation's origin record, never
    /// Inbox slot 282's.
    pub timing: abci::GenerationTiming,
    /// Shared chain constants.
    pub params: &'a ChainParams,
    /// The forced inclusion cursor after the parent: the queue entries the chain has consumed.
    pub forced_cursor: u64,
}

/// The checks of [`verify_envelope`] that select the block's ruleset and stop
/// ([`abci::app::select_block_rules`]), none of which reads staking state; returns the anchor
/// the block carries, for [`verify_selected_envelope`]. A caller that reads the parent's staking
/// words for the block's `missBitmap` runs this first, so a block under a ruleset this software
/// lacks reports [`ValidationError::UnsupportedRuleset`] before that read.
/// `context.miss_bitmap` and `context.proposer` are not read.
pub fn select_envelope_rules(
    envelope: &EtnaEnvelope,
    context: EnvelopeContext<'_>,
) -> Result<AnchorState, ValidationError> {
    abci::app::select_block_rules(
        &chain_context(&context),
        context.params,
        envelope,
        envelope.block.header.number,
        context.bft_time_secs,
    )
    .map_err(validation_error)
}

/// The committed chain `context` describes, as the ABCI app's block rules take it.
fn chain_context<'a>(context: &EnvelopeContext<'a>) -> ChainContext<'a> {
    ChainContext {
        recovery: context.recovery,
        genesis: context.genesis,
        timing: context.timing,
        generation: context.generation,
        parent: context.parent,
        anchor: context.parent_anchor,
        forced_cursor: context.forced_cursor,
        signers: context.signers,
        parent_signers: context.parent_signers,
    }
}

/// An ABCI rejection as a [`ValidationError`]: an unsupported ruleset keeps its own variant.
fn validation_error(rejection: abci::app::Rejection) -> ValidationError {
    match rejection {
        abci::app::Rejection::Rule(rules::RuleViolation::UnsupportedRuleset { rules }) => {
            ValidationError::UnsupportedRuleset { rules }
        }
        other => ValidationError::Etna(other.to_string()),
    }
}

/// The validators of `parent_signers`, the set that signs the parent, that `last_commit`, the
/// block's LastCommit, lists without a commit for the parent block (an absent or nil entry), in
/// CometBFT order ([`abci::miss::missing_addresses`]): as in stock CometBFT, its i-th entry is the
/// i-th validator's. The caller has verified `last_commit` against `parent_signers`, so the two
/// have one entry per validator; another count is a [`ValidationError::Certificate`].
pub fn missing_validators(
    last_commit: &Commit,
    parent_signers: &Validators,
) -> Result<Vec<Address>, ValidationError> {
    let addresses = parent_signers
        .validators()
        .iter()
        .map(|validator| Address::from_slice(validator.address.as_bytes()))
        .collect::<Vec<_>>();
    let committed = last_commit
        .signatures
        .iter()
        .map(|sig| matches!(sig, CommitSig::BlockIdFlagCommit { .. }))
        .collect::<Vec<_>>();
    abci::miss::missing_addresses(&addresses, &committed).ok_or_else(|| {
        ValidationError::Certificate(format!(
            "LastCommit lists {} entries for the {} validators that sign the parent",
            committed.len(),
            addresses.len()
        ))
    })
}

/// Validates the envelope with the ABCI app's own block rules ([`abci::app::validate_block`])
/// on the authenticated parent and chain context, its `extraData` `missBitmap` against
/// [`EnvelopeContext::miss_bitmap`].
///
/// The forced inclusion rule runs last, on the parent's cursor and the block's anchor: it
/// verifies the entry proof and checks the block's first transaction, or the carried skip
/// preimage, against the entry's calldata `txHash`, but executes nothing.
pub fn verify_envelope(
    envelope: EtnaEnvelope,
    context: EnvelopeContext<'_>,
) -> Result<BlockFacts, ValidationError> {
    let anchor = select_envelope_rules(&envelope, context)?;
    verify_selected_envelope(envelope, context, anchor)
}

/// The rest of [`verify_envelope`] once [`select_envelope_rules`] selected the block's ruleset
/// and stop under the same `context` and returned `anchor`
/// ([`abci::app::validate_selected_block`]): the anchor witness is not verified again.
pub fn verify_selected_envelope(
    envelope: EtnaEnvelope,
    context: EnvelopeContext<'_>,
    anchor: AnchorState,
) -> Result<BlockFacts, ValidationError> {
    let validated = abci::app::validate_selected_block(
        &chain_context(&context),
        context.params,
        &envelope,
        envelope.block.header.number,
        context.bft_time_secs,
        context.proposer,
        context.miss_bitmap,
        anchor,
    )
    .map_err(validation_error)?;
    let header = &envelope.block.header;
    let next_parent = ParentInfo {
        number: header.number,
        hash: header.hash_slow(),
        timestamp: header.timestamp,
        gas_limit: header.gas_limit,
        gas_used: header.gas_used,
        base_fee: header
            .base_fee_per_gas
            .ok_or_else(|| ValidationError::Etna("missing base fee".into()))?,
        difficulty: header.difficulty,
        grandparent_timestamp: context.parent.timestamp,
    };
    Ok(BlockFacts {
        envelope,
        anchor: validated.anchor,
        parent: next_parent,
        forced: validated.decision,
        expected: validated.expected,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::test_utils::consensus::{
        self, FixtureCommittee, committee, nil_vote, pair, raw_block,
    };
    use tendermint::Time;

    #[test]
    fn v1_certificate_rejects_another_app_version_even_with_valid_native_signatures() {
        let (_, committee, keys) = consensus::committee(&[1, 1, 1]);
        let mut pair = consensus::pair(1, B256::ZERO, &committee, &keys, None);
        pair.block.header.version.app = 0;
        consensus::resign(&mut pair, &committee, &keys);
        assert!(
            verify_commit(
                &pair.commit,
                &pair.block.header,
                &committee.validators,
                pair.block.header.chain_id.as_str()
            )
            .is_err()
        );
    }

    #[test]
    fn real_canonical_native_commits_require_strictly_more_than_two_thirds() {
        let (_, committee, keys) = committee(&[1, 1, 1]);
        let mut block = pair(1, B256::repeat_byte(9), &committee, &keys, None);
        verify_commit(
            &block.commit,
            &block.block.header,
            &committee.validators,
            "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4",
        )
        .unwrap();
        block.commit.signatures[2] = CommitSig::BlockIdFlagAbsent;
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
    }

    #[test]
    fn native_rejects_invalid_scalars_and_recovery_ids() {
        let (_, committee, keys) = committee(&[1]);
        let original = pair(1, B256::ZERO, &committee, &keys, None);
        for mutation in 0..3 {
            let mut changed = original.clone();
            if let CommitSig::BlockIdFlagCommit { signature, .. } =
                &mut changed.commit.signatures[0]
            {
                let mut bytes = signature.as_ref().unwrap().as_bytes().to_vec();
                match mutation {
                    0 => bytes[64] = 2,
                    1 => bytes[..32].fill(0),
                    2 => {
                        let order = alloy_primitives::U256::from_be_slice(
                            &alloy_primitives::hex::decode(
                                "fffffffffffffffffffffffffffffffebaaedce6af48a03bbfd25e8cd0364141",
                            )
                            .unwrap(),
                        );
                        let high_s = order - alloy_primitives::U256::from_be_slice(&bytes[32..64]);
                        bytes[32..64].copy_from_slice(&high_s.to_be_bytes::<32>());
                        bytes[64] ^= 1;
                    }
                    _ => unreachable!(),
                }
                *signature = Some(bytes.try_into().unwrap());
            }
            assert!(
                verify_commit(
                    &changed.commit,
                    &changed.block.header,
                    &committee.validators,
                    "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
                )
                .is_err()
            );
        }
    }

    #[test]
    fn missing_validators_are_the_absent_and_nil_entries_in_set_order() {
        let (_, committee, keys) = committee(&[5, 4, 3, 2]);
        let mut block = pair(1, B256::ZERO, &committee, &keys, None);
        let address = |index: usize| {
            Address::from_slice(committee.validators.validators()[index].address.as_bytes())
        };
        assert!(missing_validators(&block.commit, &committee.validators).unwrap().is_empty());
        block.commit.signatures[3] = CommitSig::BlockIdFlagAbsent;
        block.commit.signatures[1] = nil_vote(&block, &committee, &keys, 1);
        assert_eq!(
            missing_validators(&block.commit, &committee.validators).unwrap(),
            [address(1), address(3)]
        );
        block.commit.signatures.pop();
        assert!(matches!(
            missing_validators(&block.commit, &committee.validators),
            Err(ValidationError::Certificate(message)) if message.contains("3 entries for the 4")
        ));
    }

    #[test]
    fn weighted_quorum_absent_and_nil_votes_do_not_count() {
        let (_, committee, keys) = committee(&[3, 1]);
        let mut block = pair(1, B256::ZERO, &committee, &keys, None);
        verify_commit(
            &block.commit,
            &block.block.header,
            &committee.validators,
            "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4",
        )
        .unwrap();
        block.commit.signatures[1] = CommitSig::BlockIdFlagAbsent;
        verify_commit(
            &block.commit,
            &block.block.header,
            &committee.validators,
            "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4",
        )
        .unwrap();
        let mut nil_block = pair(1, B256::ZERO, &committee, &keys, None);
        nil_block.commit.signatures[1] = nil_vote(&nil_block, &committee, &keys, 1);
        verify_commit(
            &nil_block.commit,
            &nil_block.block.header,
            &committee.validators,
            "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4",
        )
        .unwrap();
        nil_block.commit.signatures[0] = nil_vote(&nil_block, &committee, &keys, 0);
        assert!(
            verify_commit(
                &nil_block.commit,
                &nil_block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
        block.commit.signatures[0] = CommitSig::BlockIdFlagAbsent;
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
    }

    #[test]
    fn rejects_duplicate_signers_invalid_signatures_and_changed_sign_bytes() {
        let (_, committee, keys) = committee(&[1, 1, 1]);
        let original = pair(1, B256::ZERO, &committee, &keys, None);
        let mut block = original.clone();
        block.commit.signatures[1] = block.commit.signatures[0].clone();
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
        let mut block = original.clone();
        block.commit.round = 1u16.into();
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
        let mut block = original.clone();
        block.commit.height = 2u32.into();
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
        assert!(
            verify_commit(
                &original.commit,
                &original.block.header,
                &committee.validators,
                "taiko-etna-167001-g1"
            )
            .is_err()
        );
        let mut block = original.clone();
        if let CommitSig::BlockIdFlagCommit { signature, .. } = &mut block.commit.signatures[0] {
            *signature = Some(vec![0; 65].try_into().unwrap());
        }
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
        let mut block = original;
        if let CommitSig::BlockIdFlagCommit { timestamp, .. } = &mut block.commit.signatures[0] {
            *timestamp = Time::from_unix_timestamp(200, 0).unwrap();
        }
        assert!(
            verify_commit(
                &block.commit,
                &block.block.header,
                &committee.validators,
                "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4"
            )
            .is_err()
        );
    }

    /// A `BlockIdFlagCommit` slot for validator `index` holding its signature over a vote of
    /// `vote_type`, `round` and `block_id` at the commit's height.
    fn signed_slot(
        pair: &CertifiedBlock,
        committee: &FixtureCommittee,
        keys: &[consensus::SigningKey],
        index: usize,
        vote_type: Type,
        round: u16,
        block_id: Option<tendermint::block::Id>,
    ) -> CommitSig {
        let validator = &committee.validators.validators()[index];
        let key = keys.iter().find(|key| consensus::public_key(key) == validator.pub_key).unwrap();
        let timestamp = pair.block.header.time;
        let vote = Vote {
            vote_type,
            height: pair.commit.height,
            round: round.into(),
            block_id,
            timestamp: Some(timestamp),
            validator_address: validator.address,
            validator_index: u32::try_from(index).unwrap().try_into().unwrap(),
            signature: None,
            extension: vec![],
            extension_signature: None,
        };
        let bytes = Protobuf::<RawVote>::encode_length_delimited_vec(CanonicalVote::new(
            vote,
            pair.block.header.chain_id.clone(),
        ));
        CommitSig::BlockIdFlagCommit {
            validator_address: validator.address,
            timestamp,
            signature: Some(consensus::sign(key, &bytes)),
        }
    }

    /// PROOF-6.2-17 (vectors 17.m..q): only the precommits of one round for the block's BlockID,
    /// with the commit's part-set header, count. Prevotes, precommits of several rounds that only
    /// together pass 2/3, a nil or other-block precommit presented as a commit vote, and votes
    /// for the header hash under another part-set header are refused; a commit of a later round
    /// than the successor's LastCommit is accepted.
    #[test]
    fn commit_rule_counts_one_round_of_precommits_for_the_block_id() {
        const CHAIN: &str = "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4";
        let (_, committee, keys) = committee(&[1, 1, 1]);
        let original = pair(1, B256::repeat_byte(9), &committee, &keys, None);
        let verify = |block: &CertifiedBlock| {
            verify_commit(&block.commit, &block.block.header, &committee.validators, CHAIN)
        };
        verify(&original).unwrap();
        let id = original.commit.block_id;
        let all = |vote_type, round, block_id| {
            let mut block = original.clone();
            block.commit.signatures = (0..3)
                .map(|i| signed_slot(&block, &committee, &keys, i, vote_type, round, block_id))
                .collect();
            block
        };
        // 17.m: prevotes of every validator for the block's BlockID.
        assert!(verify(&all(Type::Prevote, 0, Some(id))).is_err(), "17.m");
        // 17.n: one precommit of round 0 and two of round 1, under either round.
        for round in [0u16, 1] {
            let mut block = original.clone();
            block.commit.round = round.into();
            block.commit.signatures = (0..3)
                .map(|i| {
                    let signed_round = if i == 0 { 0 } else { 1 };
                    signed_slot(
                        &block,
                        &committee,
                        &keys,
                        i,
                        Type::Precommit,
                        signed_round,
                        Some(id),
                    )
                })
                .collect();
            assert!(verify(&block).is_err(), "17.n under round {round}");
        }
        // 17.o: a nil precommit, or one for another BlockID, presented as a vote for the block.
        let other = tendermint::block::Id { hash: Hash::Sha256([7; 32]), ..id };
        for vote in [None, Some(other)] {
            let mut block = original.clone();
            block.commit.signatures[2] =
                signed_slot(&block, &committee, &keys, 2, Type::Precommit, 0, vote);
            assert!(verify(&block).is_err(), "17.o {vote:?}");
        }
        // 17.p: precommits for the header hash with another part-set header.
        let parts = tendermint::block::parts::Header::new(
            id.part_set_header.total + 1,
            id.part_set_header.hash,
        )
        .unwrap();
        let moved = tendermint::block::Id { part_set_header: parts, ..id };
        assert!(verify(&all(Type::Precommit, 0, Some(moved))).is_err(), "17.p");
        // 17.q: a complete commit of round 2 serves as well as the round-0 one.
        let mut later = all(Type::Precommit, 2, Some(id));
        later.commit.round = 2u16.into();
        verify(&later).unwrap();
    }

    /// Anchor freshness, inclusive: block 1 of the fixture is at 101 s and its anchor (L1 block
    /// 10) at 10 s, an anchor age of 91 s.
    #[test]
    fn stale_anchor_block_is_rejected() {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 1);
        let genesis = &fixture.headers[&0];
        let parent = ParentInfo {
            number: 0,
            hash: genesis.hash_slow(),
            timestamp: genesis.timestamp,
            gas_limit: genesis.gas_limit,
            gas_used: genesis.gas_used,
            base_fee: genesis.base_fee_per_gas.unwrap(),
            difficulty: genesis.difficulty,
            grandparent_timestamp: 0,
        };
        let envelope = EtnaEnvelope::decode(&fixture.blocks[&1].block.data[0]).unwrap();
        let timing =
            |max_anchor_age| abci::GenerationTiming { max_anchor_age, ..fixture.timing.origin };
        let (fresh, stale) = (timing(91), timing(90));
        let signers = fixture.committees[&0].validators.entries();
        let context = |timing| EnvelopeContext {
            recovery: None,
            bft_time_secs: 101,
            proposer: fixture.blocks[&1].block.header.proposer_address,
            signers: &signers,
            // Block 1 has no LastCommit.
            parent_signers: &[],
            miss_bitmap: 0,
            parent: &parent,
            parent_anchor: &fixture.anchors[&0],
            generation: 0,
            genesis: &fixture.snapshot.genesis,
            timing,
            params: &fixture.params,
            forced_cursor: 0,
        };

        let facts = verify_envelope(envelope.clone(), context(fresh)).unwrap();
        assert_eq!(facts.envelope.block.header.timestamp - facts.anchor.timestamp, 91);
        let error = verify_envelope(envelope, context(stale)).unwrap_err();
        let violation = rules::RuleViolation::AnchorTooOld { age: 91, max: 90 };
        assert!(
            matches!(&error, ValidationError::Etna(m) if *m == violation.to_string()),
            "{error}"
        );
    }

    /// Shared validation uses the certified header proposer and authenticated epoch payout.
    #[test]
    fn validate_certified_proposer_payout_and_unknown_proposer() {
        let fixture = crate::test_utils::consensus_mpt::Fixture::new(0, 1);
        let genesis = &fixture.headers[&0];
        let parent = ParentInfo {
            number: 0,
            hash: genesis.hash_slow(),
            timestamp: genesis.timestamp,
            gas_limit: genesis.gas_limit,
            gas_used: genesis.gas_used,
            base_fee: genesis.base_fee_per_gas.unwrap(),
            difficulty: genesis.difficulty,
            grandparent_timestamp: 0,
        };
        let envelope = EtnaEnvelope::decode(&fixture.blocks[&1].block.data[0]).unwrap();
        let original = fixture.blocks[&1].block.header.proposer_address;
        let timing = abci::GenerationTiming { max_anchor_age: 7200, ..fixture.timing.origin };
        let signers = fixture.committees[&0].validators.entries();
        let context = |proposer| EnvelopeContext {
            recovery: None,
            bft_time_secs: 101,
            proposer,
            signers: &signers,
            // Block 1 has no LastCommit.
            parent_signers: &[],
            miss_bitmap: 0,
            parent: &parent,
            parent_anchor: &fixture.anchors[&0],
            generation: 0,
            genesis: &fixture.snapshot.genesis,
            timing,
            params: &fixture.params,
            forced_cursor: 0,
        };
        let facts = verify_envelope(envelope.clone(), context(original)).unwrap();
        assert_eq!(facts.expected.beneficiary, envelope.block.header.beneficiary);
        assert_eq!(facts.expected.extra_data[0], 100);
        let mut changed = envelope.clone();
        changed.block.header.beneficiary = alloy_primitives::Address::repeat_byte(0x88);
        assert_eq!(
            verify_envelope(changed, context(original)).unwrap().expected.beneficiary,
            alloy_primitives::Address::repeat_byte(0x88)
        );
        let unknown = tendermint::account::Id::new([0xff; 20]);
        assert!(
            matches!(verify_envelope(envelope, context(unknown)), Err(ValidationError::Etna(m)) if m.contains("unknown certified proposer"))
        );
    }

    #[test]
    fn committed_body_and_el_linkage_are_checked_independently() {
        let (_, committee, keys) = committee(&[1]);
        let original = pair(1, B256::repeat_byte(3), &committee, &keys, None);
        verify_structure(&original, None, 1, B256::repeat_byte(3)).unwrap();
        let mut block = original.clone();
        block.block.data[0].push(0);
        assert!(matches!(
            verify_structure(&block, None, 1, B256::repeat_byte(3)),
            Err(ValidationError::Commitment("data"))
        ));
        let mut block = original.clone();
        block.block.header.evidence_hash = None;
        assert!(matches!(
            verify_structure(&block, None, 1, B256::repeat_byte(3)),
            Err(ValidationError::Commitment("evidence"))
        ));
        assert!(verify_structure(&original, None, 1, B256::repeat_byte(4)).is_err());
        // The lander leaves app_hash, which commits the validator state, unchecked (PROOF-6.2-42).
        let mut block = original.clone();
        block.block.header.app_hash = vec![0; 32].try_into().unwrap();
        crate::test_utils::consensus::resign(&mut block, &committee, &keys);
        verify_structure(&block, None, 1, B256::repeat_byte(3)).unwrap();
        let second = pair(2, B256::repeat_byte(5), &committee, &keys, Some(&original));
        verify_structure(&second, Some(&original), 2, B256::repeat_byte(5)).unwrap();
        let mut changed = second.clone();
        changed.block.last_commit.as_mut().unwrap().signatures[0] = CommitSig::BlockIdFlagAbsent;
        assert!(verify_structure(&changed, Some(&original), 2, B256::repeat_byte(5)).is_err());
        assert!(verify_structure(&second, None, 2, B256::repeat_byte(5)).is_err());
    }
    #[test]
    fn authenticates_initial_empty_commit_and_multi_part_blocks() {
        let (_, committee, keys) = committee(&[1]);
        let mut original = pair(1, B256::ZERO, &committee, &keys, None);
        assert_eq!(original.block.header.last_commit_hash, Some(merkle(&[])));
        verify_structure(&original, None, 1, B256::ZERO).unwrap();
        let mut wrong = original.clone();
        wrong.block.header.last_commit_hash = None;
        wrong.commit.block_id.part_set_header = block_parts(&raw_block(&wrong.block));
        assert!(verify_structure(&wrong, None, 1, B256::ZERO).is_err());
        original.commit.block_id.part_set_header =
            tendermint::block::parts::Header::new(1, Hash::Sha256([9; 32])).unwrap();
        assert!(matches!(
            verify_structure(&original, None, 1, B256::ZERO),
            Err(ValidationError::Commitment("block part set"))
        ));
        let mut big = pair(1, B256::ZERO, &committee, &keys, None);
        let mut envelope = abci::EtnaEnvelope::decode(&big.block.data[0]).unwrap();
        envelope.block.transactions.push(alloy_primitives::Bytes::from(vec![7; 70_000]));
        big.block.data[0] = envelope.encode().to_vec();
        big.block.header.data_hash = Some(merkle(
            &big.block.data.iter().map(|tx| Sha256::digest(tx).to_vec()).collect::<Vec<_>>(),
        ));
        crate::test_utils::consensus::resign(&mut big, &committee, &keys);
        assert_eq!(big.commit.block_id.part_set_header.total, 2);
        verify_structure(&big, None, 1, B256::ZERO).unwrap();
        verify_commit(
            &big.commit,
            &big.block.header,
            &committee.validators,
            "etna-rFfVfgyjbP1zElufI3Hsqar8zT_q-s2n_fB74bWyvP4",
        )
        .unwrap();
    }
}
