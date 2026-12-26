//! A checked validator set in certificate-slot order; it does not authorize the set.
use crate::key::{ConsensusKey, KeyError};
use alloc::{collections::BTreeSet, vec::Vec};
use tendermint::{Hash, account::Id};

/// One validator, in its certificate slot.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Validator {
    /// Address of the key.
    pub address: Id,
    /// Key.
    pub pub_key: ConsensusKey,
    /// Positive voting power.
    voting_power: u64,
}
impl Validator {
    /// Voting power.
    pub fn power(&self) -> u64 {
        self.voting_power
    }
}
/// A structurally valid set; the caller decides and authenticates it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Validators {
    /// Validators in CometBFT order.
    members: Vec<Validator>,
    /// Validator-set hash.
    hash: Hash,
    /// Total power, at most `MAX_TOTAL_POWER`.
    total: u64,
}
impl Validators {
    /// Builds a valid CometBFT set from `members` in any order.
    pub fn from_members(members: &[(ConsensusKey, u64)]) -> Result<Self, KeyError> {
        if members.is_empty() || members.len() > crate::params::MAX_SET_MEMBERS {
            return Err(KeyError);
        }
        let mut validators = Vec::with_capacity(members.len());
        let mut addresses = BTreeSet::new();
        let mut total = 0u64;
        for &(key, power) in members {
            if power == 0 {
                return Err(KeyError);
            }
            let address = key.address();
            if !addresses.insert(address) {
                return Err(KeyError);
            }
            total = total
                .checked_add(power)
                .filter(|total| *total <= crate::committee::MAX_TOTAL_POWER)
                .ok_or(KeyError)?;
            validators.push(Validator {
                address: Id::new(address.into_array()),
                pub_key: key,
                voting_power: power,
            });
        }
        validators.sort_by_key(|v| (core::cmp::Reverse(v.voting_power), v.address));
        // The certificate slots already have the exact order needed for the Merkle leaves.
        let hash = crate::validator::validators_hash_in_order(
            validators.iter().map(|v| (v.pub_key, v.power())),
        )?;
        Ok(Self { members: validators, hash: Hash::Sha256(hash.0), total })
    }
    /// Validators in slot order.
    pub fn validators(&self) -> &[Validator] {
        &self.members
    }
    /// The header `validators_hash`.
    pub fn hash(&self) -> Hash {
        self.hash
    }
    /// Total voting power.
    pub fn total_voting_power(&self) -> u64 {
        self.total
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::params::MAX_SET_MEMBERS;

    fn members(n: usize) -> Vec<(ConsensusKey, u64)> {
        (0..n as u64).map(|seed| (crate::test_utils::test_key(seed), 1)).collect()
    }

    #[test]
    fn from_members_rejects_129_and_zero_members() {
        assert_eq!(Validators::from_members(&[]).unwrap_err(), KeyError);
        assert_eq!(Validators::from_members(&members(MAX_SET_MEMBERS + 1)).unwrap_err(), KeyError);
        let full = Validators::from_members(&members(MAX_SET_MEMBERS)).unwrap();
        assert_eq!(full.validators().len(), 128);
        assert_eq!(full.total_voting_power(), 128);
        assert_eq!(Validators::from_members(&members(1)).unwrap().total_voting_power(), 1);
    }

    #[test]
    fn from_members_orders_by_power_and_bounds_the_total() {
        let with = |powers: [u64; 3]| {
            members(3).iter().zip(powers).map(|(m, power)| (m.0, power)).collect::<Vec<_>>()
        };
        let set = Validators::from_members(&with([1, 5, 3])).unwrap();
        assert_eq!(set.validators().iter().map(Validator::power).collect::<Vec<_>>(), [5, 3, 1]);
        let max = crate::committee::MAX_TOTAL_POWER;
        let full = Validators::from_members(&with([max - 2, 1, 1])).unwrap();
        assert_eq!(full.total_voting_power(), max);
        for powers in [[max - 1, 1, 1], [i64::MAX as u64; 3], [1, 0, 3]] {
            assert_eq!(Validators::from_members(&with(powers)).unwrap_err(), KeyError);
        }
        let (key, _) = members(1)[0];
        for power in [1, 2] {
            assert_eq!(Validators::from_members(&[(key, 1), (key, power)]).unwrap_err(), KeyError);
        }
    }

    #[test]
    fn slot_order_and_hash_match_stock_for_ties_and_mixed_powers() {
        let mut input = members(MAX_SET_MEMBERS);
        for (i, (_, power)) in input.iter_mut().enumerate() {
            *power = 1 + (i % 4) as u64;
        }
        let mut order = input.clone();
        order.sort_by_cached_key(|(key, power)| (core::cmp::Reverse(*power), key.address()));
        let expected_hash =
            crate::validator::validators_hash_in_order(order.iter().copied()).unwrap();
        for _ in 0..2 {
            input.reverse();
            let actual = Validators::from_members(&input).unwrap();
            assert_eq!(actual.hash(), Hash::Sha256(expected_hash.0));
            assert_eq!(actual.total_voting_power(), input.iter().map(|(_, p)| p).sum::<u64>());
            assert_eq!(actual.validators().len(), order.len());
            for (slot, (key, power)) in actual.validators().iter().zip(&order) {
                assert_eq!(slot.pub_key, *key);
                assert_eq!(slot.address.as_bytes(), key.address().as_slice());
                assert_eq!(slot.power(), *power);
            }
        }
    }
}
