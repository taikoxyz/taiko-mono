//! A checked validator set in certificate-slot order; it does not authorize the set.
use crate::key::{ConsensusKey, KeyError};
use alloc::{collections::BTreeSet, vec::Vec};
use tendermint::{Hash, account::Id};

/// One validator, in its certificate slot.
#[derive(Clone, Debug)]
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
#[derive(Clone, Debug)]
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
        let mut addresses = BTreeSet::new();
        let mut total = 0u64;
        for (key, power) in members {
            if *power == 0 || !addresses.insert(key.address()) {
                return Err(KeyError);
            }
            total = total
                .checked_add(*power)
                .filter(|total| *total <= crate::committee::MAX_TOTAL_POWER)
                .ok_or(KeyError)?;
        }
        let mut validators = members
            .iter()
            .map(|(key, power)| Validator {
                address: Id::new(key.address().into_array()),
                pub_key: *key,
                voting_power: *power,
            })
            .collect::<Vec<_>>();
        validators.sort_by_key(|v| (core::cmp::Reverse(v.voting_power), v.address));
        let hash = crate::validator::validators_hash(members)?;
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
}
