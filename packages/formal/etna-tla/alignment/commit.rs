//! Validate the distinct voting power in one CometBFT commit.

use std::collections::BTreeSet;

use abci::key::ConsensusKey;
use alloy_primitives::Address;
use anyhow::{Result, ensure};

pub(crate) fn check_commit(
    h: u64,
    signing: &[(ConsensusKey, u64)],
    votes: Vec<String>,
) -> Result<BTreeSet<Address>> {
    let mut signed = BTreeSet::new();
    for address in votes {
        ensure!(signed.insert(address.parse::<Address>()?), "duplicate signer at {h}");
    }
    let mut members = BTreeSet::new();
    let mut total = 0u128;
    let mut voted = 0u128;
    for (key, power) in signing {
        let address = key.address();
        ensure!(members.insert(address) && *power > 0, "invalid member at {h}");
        total += u128::from(*power);
        if signed.contains(&address) {
            voted += u128::from(*power);
        }
    }
    ensure!(signed.is_subset(&members) && 3 * voted > 2 * total, "invalid commit at {h}");
    Ok(signed)
}
