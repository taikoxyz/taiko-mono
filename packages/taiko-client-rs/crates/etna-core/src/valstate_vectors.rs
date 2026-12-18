//! Stock CometBFT validator-state vectors replayed through the replica.

use alloy_primitives::{B256, U256, hex};
use alloy_sol_types::{
    SolType,
    sol_data::{Array, FixedBytes, Int, Uint},
};
use serde_json::Value;

use super::{ValSet, ValState};
use crate::{comet::validators::Validators, committee, key::ConsensusKey, params::MAX_SET_MEMBERS};

// Alloy's ABI encoder, independent of the replica's hand-written one.
fn abi_preimage(state: &ValState) -> Vec<u8> {
    type Rows = Array<(Uint<8>, FixedBytes<32>, Uint<64>, Int<64>)>;
    type Preimage = (FixedBytes<32>, Uint<256>, Rows, Uint<256>, Rows, Uint<256>);
    let rows = |set: &ValSet| {
        set.entries
            .iter()
            .map(|entry| (entry.key.prefix(), entry.key.x(), entry.power as u64, entry.priority))
            .collect::<Vec<_>>()
    };
    Preimage::abi_encode_params(&(
        B256::new(hex!("45544e415f56414c5f53544154455f5631000000000000000000000000000000")),
        U256::from(state.height),
        rows(&state.current),
        U256::from(state.current.proposer),
        rows(&state.next),
        U256::from(state.next.proposer),
    ))
}

#[test]
fn stock_maximum_committee_replays_at_max_total_power() {
    let vectors = super::tests::vectors();
    let case = vectors.case("maximum_128_members");
    let genesis = super::tests::updates(&vectors.keys, &case.steps[0]);
    assert_eq!(genesis.len(), MAX_SET_MEMBERS);
    assert_eq!(genesis.iter().map(|(_, power)| power).sum::<u64>(), committee::MAX_TOTAL_POWER);
    let stock_hash = case.validators_hash.unwrap();
    let native = Validators::from_members(&genesis).unwrap();
    assert_eq!(B256::from_slice(native.hash().as_bytes()), stock_hash);
    let mut state = ValState::genesis(0, &genesis).unwrap();
    for (index, step) in case.steps.iter().enumerate() {
        if index > 0 {
            state = state.advance(&[]).unwrap();
        }
        assert_eq!(state, super::tests::expected(&vectors.keys, step), "step {index}");
        let preimage = state.encode();
        assert_eq!(preimage.len(), 32 * (8 + 4 * 2 * MAX_SET_MEMBERS));
        assert_eq!(preimage, abi_preimage(&state));
        for set in [&state.current, &state.next] {
            assert_eq!(set.validators_hash().unwrap(), stock_hash, "step {index}");
        }
    }
    assert_eq!(state.height, 3);
}

// The expected hash comes from the stock wire oracle.
#[test]
fn canonical_set_native_hash_tracks_changes_and_excludes_proposer_state() {
    let oracle: Value = serde_json::from_str(include_str!("../testdata/comet-wire.json")).unwrap();
    let entries: Vec<(ConsensusKey, u64)> = oracle["members"]
        .as_array()
        .unwrap()
        .iter()
        .map(|member| {
            (
                ConsensusKey::from_slice(&hex::decode(member["key"].as_str().unwrap()).unwrap())
                    .unwrap(),
                member["power"].as_u64().unwrap(),
            )
        })
        .collect();
    let expected: B256 = oracle["validators_hash"].as_str().unwrap().parse().unwrap();
    let mut state = ValState::genesis(0, &entries[..1]).unwrap();
    assert_ne!(state.next.validators_hash().unwrap(), expected);
    state = state.advance(&entries[1..]).unwrap();
    assert_eq!(state.next.validators_hash().unwrap(), expected);
    assert_ne!(state.current.validators_hash().unwrap(), expected);
    state = state.advance(&[]).unwrap();
    assert_eq!(state.current.validators_hash().unwrap(), expected);
    let state_hash = state.hash();
    state.next.proposer = (state.next.proposer + 1) % state.next.entries.len();
    assert_ne!(state.hash(), state_hash);
    assert_eq!(state.next.validators_hash().unwrap(), expected);
    let state_hash = state.hash();
    for (index, entry) in state.next.entries.iter_mut().enumerate() {
        entry.priority = if index == 0 { i64::MIN } else { i64::MAX };
    }
    assert_ne!(state.hash(), state_hash);
    assert_eq!(state.next.validators_hash().unwrap(), expected);
    state = state.advance(&[(entries[0].0, 11), (entries[1].0, 0)]).unwrap();
    assert_ne!(state.next.validators_hash().unwrap(), expected);
    state = state.advance(&entries).unwrap();
    assert_eq!(state.next.validators_hash().unwrap(), expected);
    state.next.entries[0].power = -1;
    assert!(state.next.validators_hash().is_err());
}
