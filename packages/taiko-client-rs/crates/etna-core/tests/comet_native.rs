//! Public native Comet verification boundary regressions.
use alloy_primitives::hex;
use etna_core::{comet::validators::Validators, key::ConsensusKey};

fn member(power: u64) -> (ConsensusKey, u64) {
    let key = hex!("0279be667ef9dcbbac55a06295ce870b07029bfcdb2dce28d959f2815b16f81798");
    (ConsensusKey::from_slice(&key).unwrap(), power)
}

#[test]
fn public_validator_slots_reject_unchecked_power_and_duplicate_authority() {
    assert!(Validators::from_members(&[]).is_err());
    assert!(Validators::from_members(&[member(0)]).is_err());
    assert!(Validators::from_members(&[member(u64::MAX)]).is_err());
    assert!(Validators::from_members(&[member(1), member(1)]).is_err());
    let valid = Validators::from_members(&[member(1)]).unwrap();
    assert_eq!(valid.total_voting_power(), 1);
}

use alloy_primitives::keccak256;
use etna_core::comet::{
    codec::{CodecError, checked_block_proto, decode_canonical_block, decode_canonical_commit},
    native::{Block, Commit, CommitSig, RawBlock, RawCommit, RawCommitSig},
    verify::{
        BftError, commit_hash, decode_and_verify_body_at_origin, verify_body_at_origin,
        verify_native_commit,
    },
};
use k256::ecdsa::SigningKey;
use prost::Message;
use tendermint::{
    Hash, Vote,
    block::parts,
    vote::{CanonicalVote, Type},
};
use tendermint_proto::{Protobuf, v0_38::types::CanonicalVote as RawVote};

fn fixtures() -> Vec<serde_json::Value> {
    [
        include_str!("../testdata/cometbft-v0.40/vectors.json"),
        include_str!("../testdata/cometbft-v0.40/differential.json"),
    ]
    .into_iter()
    .flat_map(|s| {
        serde_json::from_str::<serde_json::Value>(s).unwrap()["vectors"].as_array().unwrap().clone()
    })
    .collect()
}
fn bytes(v: &serde_json::Value) -> Vec<u8> {
    alloy_primitives::hex::decode(v.as_str().unwrap()).unwrap()
}
fn fixture(v: &serde_json::Value) -> (Vec<u8>, Block, Commit, Validators, Vec<SigningKey>) {
    let raw = bytes(&v["block_proto"]);
    let (_, block) = decode_canonical_block(&raw).unwrap();
    let commit = if v["commit_proto"].is_string() {
        decode_canonical_commit(&bytes(&v["commit_proto"])).unwrap()
    } else {
        serde_json::from_value(v["commit_rpc"]["signed_header"]["commit"].clone()).unwrap()
    };
    let powers: Vec<u64> =
        v["powers"].as_str().unwrap_or("10,30").split(',').map(|s| s.parse().unwrap()).collect();
    let keys: Vec<_> = (1..=powers.len())
        .map(|i| SigningKey::from_slice(&[u8::try_from(i).unwrap(); 32]).unwrap())
        .collect();
    let members: Vec<_> = keys
        .iter()
        .zip(powers)
        .map(|(key, power)| {
            let public = key.verifying_key().to_encoded_point(true);
            (ConsensusKey::from_slice(public.as_bytes()).unwrap(), power)
        })
        .collect();
    (raw, block, commit, Validators::from_members(&members).unwrap(), keys)
}
fn sign(
    commit: &Commit,
    block: &Block,
    validators: &Validators,
    keys: &[SigningKey],
    index: usize,
    nil: bool,
) -> CommitSig {
    let validator = &validators.validators()[index];
    let timestamp = block.header.time;
    let vote = Vote {
        vote_type: Type::Precommit,
        height: commit.height,
        round: commit.round,
        block_id: (!nil).then_some(commit.block_id),
        timestamp: Some(timestamp),
        validator_address: validator.address,
        validator_index: u32::try_from(index).unwrap().try_into().unwrap(),
        signature: None,
        extension: vec![],
        extension_signature: None,
    };
    let message = Protobuf::<RawVote>::encode_length_delimited_vec(CanonicalVote::new(
        vote,
        block.header.chain_id.clone(),
    ));
    let key = keys
        .iter()
        .find(|k| {
            k.verifying_key().to_encoded_point(true).as_bytes() == validator.pub_key.as_bytes()
        })
        .unwrap();
    let (sig, recovery) = key.sign_prehash_recoverable(keccak256(message).as_slice()).unwrap();
    let signature =
        Some([sig.to_bytes().as_slice(), &[recovery.to_byte()]].concat().try_into().unwrap());
    if nil {
        CommitSig::BlockIdFlagNil { validator_address: validator.address, timestamp, signature }
    } else {
        CommitSig::BlockIdFlagCommit { validator_address: validator.address, timestamp, signature }
    }
}
fn resign(commit: &mut Commit, block: &Block, validators: &Validators, keys: &[SigningKey]) {
    commit.height = block.header.height;
    commit.block_id.hash = etna_core::comet::verify::header_hash(&block.header);
    commit.signatures = (0..validators.validators().len())
        .map(|i| sign(commit, block, validators, keys, i, false))
        .collect();
}

#[test]
fn offline_stock_go_vectors_preserve_wire_qc_body_and_foreign_evidence() {
    for v in fixtures() {
        let (raw, block, commit, validators, _) = fixture(&v);
        let name = v["name"].as_str().unwrap();
        let proto = checked_block_proto(&raw, &block).unwrap();
        assert_eq!(proto.encode_to_vec(), raw, "{name}");
        let restored =
            decode_canonical_commit(&RawCommit::from(commit.clone()).encode_to_vec()).unwrap();
        assert_eq!(restored, commit, "{name}");
        let qc = verify_native_commit(
            &commit,
            &block.header,
            &validators,
            block.header.chain_id.as_str(),
        );
        assert_eq!(
            qc.is_ok(),
            block.header.version.app == etna_core::comet::APP_VERSION,
            "{name}: {qc:?}"
        );
        assert_eq!(
            block.header.evidence_hash.unwrap().as_bytes(),
            bytes(&v["evidence_hash"]),
            "{name}"
        );
        let tx = verify_body_at_origin(&raw, &block, block.header.height.value(), 0)
            .unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(tx, block.data[0], "{name}");
        let decoded = decode_and_verify_body_at_origin(&raw, block.header.height.value(), 0)
            .unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(decoded, (proto, block), "{name}");
    }
}

#[test]
fn canonical_codecs_reject_unknown_fields_mutated_projection_and_absent_shape() {
    let (raw, mut block, commit, _, _) = fixture(&fixtures()[0]);
    let mut changed = block.clone();
    changed.header.validators_hash = Hash::Sha256([9; 32]);
    assert!(matches!(
        verify_body_at_origin(&raw, &changed, 1, 0),
        Err(BftError::Codec(CodecError::ProjectionMismatch))
    ));
    block.data[0].push(1);
    assert!(checked_block_proto(&raw, &block).is_err());
    let mut noncanonical = raw;
    noncanonical.extend_from_slice(&[0xf8, 0x07, 1]);
    assert!(decode_canonical_block(&noncanonical).is_err());
    assert!(matches!(
        decode_and_verify_body_at_origin(&noncanonical, 1, 0),
        Err(BftError::Codec(CodecError::NoncanonicalBlock))
    ));
    let mut noncanonical = RawCommit::from(commit.clone()).encode_to_vec();
    noncanonical.extend_from_slice(&[0xf8, 0x07, 1]);
    assert!(decode_canonical_commit(&noncanonical).is_err());
    let mut malformed = RawCommit::from(commit);
    malformed.signatures[0] = RawCommitSig { block_id_flag: 1, ..Default::default() };
    assert!(decode_canonical_commit(&malformed.encode_to_vec()).is_err());
}

#[test]
fn native_qc_checks_part_set_validator_hash_and_late_nil_signatures() {
    let (_, block, mut commit, validators, keys) = fixture(&fixtures()[0]);
    resign(&mut commit, &block, &validators, &keys);
    for total in [false, true] {
        let mut changed = commit.clone();
        if total {
            changed.block_id.part_set_header.total += 1;
        } else {
            changed.block_id.part_set_header.hash = Hash::Sha256([8; 32]);
        }
        assert!(
            verify_native_commit(
                &changed,
                &block.header,
                &validators,
                block.header.chain_id.as_str()
            )
            .is_err()
        );
    }
    let mut header = block.header.clone();
    header.validators_hash = Hash::Sha256([9; 32]);
    let mut changed_block = block.clone();
    changed_block.header = header;
    let mut changed = commit.clone();
    resign(&mut changed, &changed_block, &validators, &keys);
    assert!(
        verify_native_commit(
            &changed,
            &changed_block.header,
            &validators,
            block.header.chain_id.as_str()
        )
        .is_err()
    );
    commit.signatures[1] = sign(&commit, &block, &validators, &keys, 1, true);
    verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
        .unwrap();
    if let CommitSig::BlockIdFlagNil { signature, .. } = &mut commit.signatures[1] {
        *signature = Some(vec![0; 65].try_into().unwrap());
    }
    assert!(
        verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
            .is_err()
    );
}

/// The block's protobuf with the header and last commit of `block`.
fn encode(raw: &[u8], block: &Block) -> Vec<u8> {
    let mut proto = RawBlock::decode(raw).unwrap();
    proto.header = Some(block.header.clone().into());
    proto.last_commit = Some(block.last_commit.clone().unwrap_or_default().into());
    proto.encode_to_vec()
}

#[test]
fn empty_ancestry_is_authorized_only_at_checked_nonzero_origin_plus_one() {
    let (raw, mut block, commit, _, _) = fixture(&fixtures()[0]);
    block.header.height = 42u32.into();
    let raw = encode(&raw, &block);
    assert_eq!(verify_body_at_origin(&raw, &block, 42, 41).unwrap(), block.data[0]);
    for wrong_origin in [0, 42, u64::MAX] {
        assert!(verify_body_at_origin(&raw, &block, 42, wrong_origin).is_err());
    }

    block.header.last_block_id = Some(commit.block_id);
    let raw = encode(&raw, &block);
    assert!(verify_body_at_origin(&raw, &block, 42, 41).is_err());
}

#[test]
fn a_last_commit_is_accepted_only_after_the_first_block() {
    let (raw, mut block, mut previous_commit, _, _) = fixture(&fixtures()[0]);
    previous_commit.height = 42u32.into();
    block.header.height = 43u32.into();
    block.header.last_block_id = Some(previous_commit.block_id);
    block.header.last_commit_hash = Some(commit_hash(&previous_commit));
    block.last_commit = Some(previous_commit);
    let raw = encode(&raw, &block);

    assert!(verify_body_at_origin(&raw, &block, 43, 41).is_ok());
    assert_eq!(decode_and_verify_body_at_origin(&raw, 43, 41).unwrap().1, block);

    let mut changed = block.clone();
    changed.last_commit.as_mut().unwrap().signatures[0] = CommitSig::BlockIdFlagAbsent;
    assert!(matches!(
        decode_and_verify_body_at_origin(&encode(&raw, &changed), 43, 41),
        Err(BftError::Commitment("last commit"))
    ));

    for wrong_origin in [42, 43, u64::MAX] {
        assert!(
            verify_body_at_origin(&raw, &block, 43, wrong_origin).is_err() &&
                decode_and_verify_body_at_origin(&raw, 43, wrong_origin).is_err(),
            "origin {wrong_origin}"
        );
    }
}

/// Stock CometBFT certifies the bytes that the proposer sent. It ignores a protobuf field that it
/// does not know, and the round and block id of the first block's unsigned last commit. No header
/// field commits them, so they must not keep the certified block from verifying.
#[test]
fn a_certified_first_block_verifies_whatever_its_uncommitted_bytes_hold() {
    for origin in [0, 41] {
        let height = origin + 1;
        let (raw, mut block, mut commit, validators, keys) = fixture(&fixtures()[0]);
        block.header.height = u32::try_from(height).unwrap().into();
        let mut proto = RawBlock::decode(encode(&raw, &block).as_slice()).unwrap();
        let last_commit = proto.last_commit.as_mut().unwrap();
        last_commit.round = 7;
        last_commit.block_id = Some(commit.block_id.into());
        let mut certified = proto.encode_to_vec();
        certified.extend_from_slice(&[0xf8, 0x07, 1]);
        commit.block_id.part_set_header = parts::Header::new(
            1,
            Hash::Sha256(tendermint::merkle::simple_hash_from_byte_vectors::<sha2::Sha256>(&[
                certified.clone(),
            ])),
        )
        .unwrap();
        resign(&mut commit, &block, &validators, &keys);
        verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
            .unwrap();

        let canonical = RawBlock::decode(certified.as_slice()).unwrap().encode_to_vec();
        let (_, decoded) = decode_and_verify_body_at_origin(&canonical, height, origin).unwrap();
        assert_eq!(decoded, block);
        assert_eq!(
            verify_body_at_origin(&canonical, &decoded, height, origin).unwrap(),
            block.data[0]
        );
    }
}

#[test]
fn native_quorum_is_strictly_power_weighted_and_nil_votes_never_add_power() {
    let (_, mut block, mut commit, _, keys) = fixture(&fixtures()[0]);
    let make = |power, key: &SigningKey| {
        let public = key.verifying_key().to_encoded_point(true);
        (ConsensusKey::from_slice(public.as_bytes()).unwrap(), power)
    };
    let validators = Validators::from_members(&[make(20, &keys[0]), make(10, &keys[1])]).unwrap();
    block.header.validators_hash = validators.hash();
    resign(&mut commit, &block, &validators, &keys);
    verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
        .unwrap();
    commit.signatures[1] = CommitSig::BlockIdFlagAbsent;
    assert!(
        verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
            .is_err(),
        "exactly 2/3 must fail"
    );
    commit.signatures[1] = sign(&commit, &block, &validators, &keys, 1, true);
    assert!(
        verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
            .is_err(),
        "nil adds zero block power"
    );
    let max = etna_core::committee::MAX_TOTAL_POWER;
    assert!(Validators::from_members(&[make(max, &keys[0]), make(1, &keys[1])]).is_err());
    assert!(Validators::from_members(&[make(max + 1, &keys[0])]).is_err());
}

#[test]
fn body_enforces_single_transaction_before_any_envelope_interpretation() {
    let (raw, mut block, _, _, _) = fixture(&fixtures()[0]);
    let original = RawBlock::decode(raw.as_slice()).unwrap();
    for txs in [vec![], vec![vec![1], vec![2]]] {
        let mut proto = original.clone();
        block.data = txs.clone();
        block.header.data_hash = Some(etna_core::comet::verify::data_hash(&txs));
        proto.header = Some(block.header.clone().into());
        proto.data = Some(tendermint_proto::v0_38::types::Data { txs });
        let raw = proto.encode_to_vec();
        assert!(matches!(
            verify_body_at_origin(&raw, &block, 1, 0),
            Err(BftError::TransactionCount(_))
        ));
        assert!(matches!(
            decode_and_verify_body_at_origin(&raw, 1, 0),
            Err(BftError::TransactionCount(_))
        ));
    }
}

#[test]
fn multiple_transactions_fail_before_checking_the_stale_data_hash() {
    let (raw, ..) = fixture(&fixtures()[0]);
    let mut proto = RawBlock::decode(raw.as_slice()).unwrap();
    proto.data.as_mut().unwrap().txs.push(vec![2]);
    assert!(matches!(
        decode_and_verify_body_at_origin(&proto.encode_to_vec(), 1, 0),
        Err(BftError::TransactionCount(2))
    ));
}
