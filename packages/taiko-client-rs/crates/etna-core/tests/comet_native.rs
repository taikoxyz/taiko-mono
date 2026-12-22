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
    codec::{checked_block_proto, decode_canonical_block, decode_canonical_commit},
    native::{Block, Commit, CommitSig, PublicKey, RawBlock, RawCommit, RawCommitSig, Signature},
    verify::{
        BftError, CertifiedBlockRef, block_parts, commit_hash, verify_body_at_start,
        verify_native_commit, verify_structure_at_start,
    },
};
use k256::ecdsa::SigningKey;
use prost::Message;
use tendermint::{
    Hash, Time, Vote,
    block::{Id, Round, parts},
    vote::{CanonicalVote, Type},
};
use tendermint_proto::{
    Protobuf, google::protobuf::Timestamp, v0_38::types::CanonicalVote as RawVote,
};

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
fn view<'a>(raw: &'a [u8], block: &'a Block, commit: &'a Commit) -> CertifiedBlockRef<'a> {
    CertifiedBlockRef { raw_block: raw, block, commit }
}
/// Validator `index`'s signature of one vote at the block's height and time.
fn vote_signature(
    block: &Block,
    validators: &Validators,
    keys: &[SigningKey],
    index: usize,
    vote_type: Type,
    round: Round,
    block_id: Option<Id>,
) -> Option<Signature> {
    let validator = &validators.validators()[index];
    let vote = Vote {
        vote_type,
        height: block.header.height,
        round,
        block_id,
        timestamp: Some(block.header.time),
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
    Some([sig.to_bytes().as_slice(), &[recovery.to_byte()]].concat().try_into().unwrap())
}
fn sign(
    commit: &Commit,
    block: &Block,
    validators: &Validators,
    keys: &[SigningKey],
    index: usize,
    nil: bool,
) -> CommitSig {
    let validator_address = validators.validators()[index].address;
    let timestamp = block.header.time;
    let block_id = (!nil).then_some(commit.block_id);
    let signature =
        vote_signature(block, validators, keys, index, Type::Precommit, commit.round, block_id);
    if nil {
        CommitSig::BlockIdFlagNil { validator_address, timestamp, signature }
    } else {
        CommitSig::BlockIdFlagCommit { validator_address, timestamp, signature }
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
        assert_eq!(block_parts(&proto).unwrap(), commit.block_id.part_set_header, "{name}");
        assert_eq!(
            block.header.evidence_hash.unwrap().as_bytes(),
            bytes(&v["evidence_hash"]),
            "{name}"
        );
        let tx = verify_body_at_start(view(&raw, &block, &commit), block.header.height.value(), 0)
            .unwrap_or_else(|e| panic!("{name}: {e}"));
        assert_eq!(tx, block.data[0], "{name}");
    }
}

#[test]
fn canonical_codecs_reject_unknown_fields_mutated_projection_and_absent_shape() {
    let (raw, mut block, commit, _, _) = fixture(&fixtures()[0]);
    block.data[0].push(1);
    assert!(checked_block_proto(&raw, &block).is_err());
    let mut noncanonical = raw;
    noncanonical.extend_from_slice(&[0xf8, 0x07, 1]);
    assert!(decode_canonical_block(&noncanonical).is_err());
    let mut noncanonical = RawCommit::from(commit.clone()).encode_to_vec();
    noncanonical.extend_from_slice(&[0xf8, 0x07, 1]);
    assert!(decode_canonical_commit(&noncanonical).is_err());
    let mut malformed = RawCommit::from(commit);
    malformed.signatures[0] = RawCommitSig { block_id_flag: 1, ..Default::default() };
    assert!(decode_canonical_commit(&malformed.encode_to_vec()).is_err());
}

#[test]
fn native_qc_checks_full_parts_validator_hash_and_late_nil_signatures() {
    let (raw, block, mut commit, validators, keys) = fixture(&fixtures()[0]);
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
        assert!(verify_body_at_start(view(&raw, &block, &changed), 1, 0).is_err());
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

fn rebind_block(
    raw: &mut RawBlock,
    block: &Block,
    commit: &mut Commit,
    validators: &Validators,
    keys: &[SigningKey],
) -> Vec<u8> {
    raw.header = Some(block.header.clone().into());
    raw.last_commit = Some(block.last_commit.clone().unwrap_or_default().into());
    commit.block_id.part_set_header = block_parts(raw).unwrap();
    resign(commit, block, validators, keys);
    raw.encode_to_vec()
}

#[test]
fn empty_ancestry_is_authorized_only_at_checked_nonzero_start_plus_one() {
    let (raw, mut block, mut commit, validators, keys) = fixture(&fixtures()[0]);
    let mut proto = RawBlock::decode(raw.as_slice()).unwrap();
    block.header.height = 42u32.into();
    let raw = rebind_block(&mut proto, &block, &mut commit, &validators, &keys);
    let first = view(&raw, &block, &commit);
    assert_eq!(verify_body_at_start(first, 42, 41).unwrap(), block.data[0]);
    assert!(verify_structure_at_start(first, None, 42, 41).is_ok());
    for wrong_start in [0, 42, u64::MAX] {
        assert!(verify_body_at_start(first, 42, wrong_start).is_err());
        assert!(verify_structure_at_start(first, None, 42, wrong_start).is_err());
    }

    block.header.last_block_id = Some(commit.block_id);
    let raw = rebind_block(&mut proto, &block, &mut commit, &validators, &keys);
    let first = view(&raw, &block, &commit);
    assert!(verify_body_at_start(first, 42, 41).is_err());
    assert!(verify_structure_at_start(first, None, 42, 41).is_err());
}

#[test]
fn nonempty_ancestry_requires_a_successor_after_generation_start() {
    let (raw, mut previous_block, mut previous_commit, validators, keys) = fixture(&fixtures()[0]);
    let mut proto = RawBlock::decode(raw.as_slice()).unwrap();
    previous_block.header.height = 42u32.into();
    let previous_raw =
        rebind_block(&mut proto, &previous_block, &mut previous_commit, &validators, &keys);
    let previous = view(&previous_raw, &previous_block, &previous_commit);

    let mut block = previous_block.clone();
    block.header.height = 43u32.into();
    block.header.last_block_id = Some(previous_commit.block_id);
    block.header.last_commit_hash = Some(commit_hash(&previous_commit));
    block.last_commit = Some(previous_commit.clone());
    let mut commit = previous_commit.clone();
    let raw = rebind_block(&mut proto, &block, &mut commit, &validators, &keys);
    let successor = view(&raw, &block, &commit);

    assert!(verify_body_at_start(successor, 43, 41).is_ok());
    assert!(verify_structure_at_start(successor, Some(previous), 43, 41).is_ok());
    assert!(verify_structure_at_start(successor, None, 43, 41).is_err());

    let mut changed = block.clone();
    changed.last_commit.as_mut().unwrap().signatures[0] = CommitSig::BlockIdFlagAbsent;
    let mut changed_commit = commit.clone();
    let changed_raw = rebind_block(&mut proto, &changed, &mut changed_commit, &validators, &keys);
    assert!(matches!(
        verify_body_at_start(view(&changed_raw, &changed, &changed_commit), 43, 41),
        Err(BftError::Commitment("last commit"))
    ));

    let mut mismatched = previous_commit.clone();
    mismatched.block_id.part_set_header.total += 1;
    let wrong_previous = view(&previous_raw, &previous_block, &mismatched);
    assert!(verify_structure_at_start(successor, Some(wrong_previous), 43, 41).is_err());

    for wrong_start in [42, 43, u64::MAX] {
        let body = verify_body_at_start(successor, 43, wrong_start);
        let structure = verify_structure_at_start(successor, Some(previous), 43, wrong_start);
        assert!(
            body.is_err() && structure.is_err(),
            "start {wrong_start} accepted nonempty ancestry: body={}, structure={}",
            body.is_ok(),
            structure.is_ok(),
        );
    }
}

#[test]
fn part_sets_use_exact_65536_byte_boundary_and_empty_input_is_typed_error() {
    assert!(block_parts(&RawBlock::default()).is_err());
    for (length, count) in [(65535, 1), (65536, 1), (65537, 2)] {
        let mut raw = RawBlock {
            data: Some(tendermint_proto::v0_38::types::Data { txs: vec![vec![1; length - 8]] }),
            ..Default::default()
        };
        while raw.encoded_len() != length {
            let size = raw.data.as_ref().unwrap().txs[0].len();
            let next = if raw.encoded_len() < length { size + 1 } else { size - 1 };
            raw.data.as_mut().unwrap().txs[0].resize(next, 1);
        }
        let header = block_parts(&raw).unwrap();
        assert_eq!(header.total, count);
        let chunks = raw.encode_to_vec().chunks(65536).map(<[u8]>::to_vec).collect::<Vec<_>>();
        assert_eq!(
            header.hash,
            Hash::Sha256(tendermint::merkle::simple_hash_from_byte_vectors::<sha2::Sha256>(
                &chunks
            ))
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
    let (raw, mut block, mut commit, _, _) = fixture(&fixtures()[0]);
    let original = RawBlock::decode(raw.as_slice()).unwrap();
    for txs in [vec![], vec![vec![1], vec![2]]] {
        let mut proto = original.clone();
        block.data = txs.clone();
        block.header.data_hash = Some(etna_core::comet::verify::data_hash(&txs));
        proto.header = Some(block.header.clone().into());
        proto.data = Some(tendermint_proto::v0_38::types::Data { txs });
        let raw = proto.encode_to_vec();
        commit.block_id.part_set_header = block_parts(&proto).unwrap();
        assert!(matches!(
            verify_body_at_start(view(&raw, &block, &commit), 1, 0),
            Err(BftError::TransactionCount(_))
        ));
    }
}

#[test]
fn body_checks_each_header_commitment_but_not_app_hash() {
    let (raw, original, commit, validators, keys) = fixture(&fixtures()[0]);
    let mut block = original.clone();
    block.data[0].push(0);
    assert!(matches!(
        verify_body_at_start(view(&raw, &block, &commit), 1, 0),
        Err(BftError::Commitment("data"))
    ));
    let mut block = original.clone();
    block.header.evidence_hash = None;
    assert!(matches!(
        verify_body_at_start(view(&raw, &block, &commit), 1, 0),
        Err(BftError::Commitment("evidence"))
    ));
    let mut proto = RawBlock::decode(raw.as_slice()).unwrap();
    let mut block = original.clone();
    block.header.last_commit_hash = None;
    let mut resigned = commit.clone();
    let raw = rebind_block(&mut proto, &block, &mut resigned, &validators, &keys);
    assert!(matches!(
        verify_body_at_start(view(&raw, &block, &resigned), 1, 0),
        Err(BftError::Commitment("genesis last commit"))
    ));
    let mut block = original;
    block.header.app_hash = vec![0; 32].try_into().unwrap();
    let mut resigned = commit;
    let raw = rebind_block(&mut proto, &block, &mut resigned, &validators, &keys);
    verify_body_at_start(view(&raw, &block, &resigned), 1, 0).unwrap();
}

#[test]
fn native_qc_rejects_duplicate_signers_and_changed_sign_bytes() {
    let (_, block, mut commit, validators, keys) = fixture(&fixtures()[0]);
    commit.round = 0u16.into();
    resign(&mut commit, &block, &validators, &keys);
    let verify = |commit: &Commit, chain_id: &str| {
        verify_native_commit(commit, &block.header, &validators, chain_id)
    };
    let chain_id = block.header.chain_id.as_str();
    verify(&commit, chain_id).unwrap();
    assert!(verify(&commit, "taiko-etna-167001-g1").is_err());
    for mutation in 0..5 {
        let mut changed = commit.clone();
        match mutation {
            0 => changed.signatures[1] = changed.signatures[0].clone(),
            1 => changed.round = 1u16.into(),
            2 => changed.height = 2u32.into(),
            _ => {
                let CommitSig::BlockIdFlagCommit { timestamp, signature, .. } =
                    &mut changed.signatures[0]
                else {
                    unreachable!()
                };
                if mutation == 3 {
                    *signature = Some(vec![0; 65].try_into().unwrap());
                } else {
                    *timestamp = Time::from_unix_timestamp(200, 0).unwrap();
                }
            }
        }
        assert!(verify(&changed, chain_id).is_err(), "mutation {mutation}");
    }
}

/// A commit counts only one round of precommits for the block ID.
#[test]
fn native_qc_counts_one_round_of_precommits_for_the_block_id() {
    let (_, block, mut commit, validators, keys) = fixture(&fixtures()[0]);
    commit.round = 0u16.into();
    resign(&mut commit, &block, &validators, &keys);
    let slot = |index: usize, vote_type, round: u16, block_id| CommitSig::BlockIdFlagCommit {
        validator_address: validators.validators()[index].address,
        timestamp: block.header.time,
        signature: vote_signature(
            &block,
            &validators,
            &keys,
            index,
            vote_type,
            round.into(),
            block_id,
        ),
    };
    let verify = |round: u16, signatures: [CommitSig; 2]| {
        let commit =
            Commit { round: round.into(), signatures: signatures.into(), ..commit.clone() };
        verify_native_commit(&commit, &block.header, &validators, block.header.chain_id.as_str())
    };
    let id = commit.block_id;
    let precommit = |index, round, block_id| slot(index, Type::Precommit, round, block_id);
    for round in [0, 2] {
        verify(round, [0, 1].map(|i| precommit(i, round, Some(id)))).unwrap();
    }
    assert!(verify(0, [0, 1].map(|i| slot(i, Type::Prevote, 0, Some(id)))).is_err());
    for round in [0, 1] {
        assert!(verify(round, [precommit(0, 0, Some(id)), precommit(1, 1, Some(id))]).is_err());
    }
    let other = Id { hash: Hash::Sha256([7; 32]), ..id };
    for vote in [None, Some(other)] {
        assert!(verify(0, [precommit(0, 0, Some(id)), precommit(1, 0, vote)]).is_err());
    }
    let parts = parts::Header::new(id.part_set_header.total + 1, id.part_set_header.hash).unwrap();
    let moved = Id { part_set_header: parts, ..id };
    assert!(verify(0, [0, 1].map(|i| precommit(i, 0, Some(moved)))).is_err());
}

#[test]
fn commit_json_keeps_epoch_votes_and_requires_explicit_timestamps() {
    for v in fixtures() {
        let name = &v["name"];
        let json = &v["commit_rpc"]["signed_header"]["commit"];
        let commit: Commit = serde_json::from_value(json.clone()).unwrap();
        if v["commit_proto"].is_string() {
            assert_eq!(
                RawCommit::from(commit).encode_to_vec(),
                bytes(&v["commit_proto"]),
                "{name}"
            );
        }
        for index in 0..json["signatures"].as_array().unwrap().len().min(2) {
            let mut missing = json.clone();
            missing["signatures"][index].as_object_mut().unwrap().remove("timestamp").unwrap();
            let mut null = json.clone();
            null["signatures"][index]["timestamp"] = serde_json::Value::Null;
            for changed in [missing, null] {
                assert!(serde_json::from_str::<Commit>(&changed.to_string()).is_err(), "{name}");
                assert!(serde_json::from_value::<Commit>(changed).is_err(), "{name}");
            }
        }
    }
}

#[test]
fn commit_protobuf_rejects_signature_widths_and_malformed_metadata() {
    let (_, _, commit, _, _) = fixture(&fixtures()[0]);
    let valid = RawCommit::from(commit);
    for width in [0, 32, 64, 66, 96] {
        let mut raw = valid.clone();
        raw.signatures[0].signature.resize(width, 0);
        assert!(Commit::try_from(raw).is_err(), "signature width {width}");
    }
    for mutation in 0..9 {
        let mut raw = valid.clone();
        match mutation {
            0 => raw.height = -1,
            1 => raw.round = -1,
            2 => raw.block_id = None,
            3 => raw.signatures[0].block_id_flag = 0,
            4 => drop(raw.signatures[0].validator_address.pop()),
            5 => raw.signatures[0].timestamp = None,
            6 => raw.signatures[0].timestamp.as_mut().unwrap().nanos = 1_000_000_000,
            7 => raw.signatures[0].block_id_flag = 1,
            _ => {
                raw.signatures[0] = CommitSig::BlockIdFlagAbsent.into();
                raw.signatures[0].timestamp = Some(Timestamp { seconds: 0, nanos: 0 });
            }
        }
        assert!(Commit::try_from(raw).is_err(), "malformed certificate mutation {mutation}");
    }
    let absent = RawCommitSig::from(CommitSig::BlockIdFlagAbsent);
    assert_eq!(CommitSig::try_from(absent).unwrap(), CommitSig::BlockIdFlagAbsent);
}

#[test]
fn foreign_evidence_keys_keep_all_stock_algorithm_tags() {
    for (tag, kind) in [
        (1u8, "tendermint/PubKeyEd25519"),
        (2, "tendermint/PubKeySecp256k1"),
        (3, "cometbft/PubKeyBls12_381"),
        (4, "cometbft/PubKeyMlDsa65"),
        (5, "tendermint/PubKeySecp256k1eth"),
    ] {
        let encoded = vec![(tag << 3) | 2, 3, 0, 7, 0];
        let key = PublicKey::decode(encoded.as_slice()).unwrap();
        assert_eq!(key.encode_to_vec(), encoded, "stock key tag {tag} must not disappear");
        let json = serde_json::to_value(&key).unwrap();
        assert_eq!(json["type"], kind);
        assert_eq!(json["value"], "AAcA");
        let restored: PublicKey = serde_json::from_value(json).unwrap();
        assert_eq!(restored.encode_to_vec(), encoded);
    }
}
