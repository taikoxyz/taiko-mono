//! Offline plan summary for comparing with other operators; never a trust or signing signal.
use super::{RecoveryCommandError, plan::RecoveryPlan};
use abci::{key::ConsensusKey, l1::layout::inbox};
use alloy_primitives::{B256, U256, keccak256};
use serde::{Deserialize, Serialize};
use std::path::Path;

/// What a plan fixes, and whether a home holds its genesis. Trust is read from the running
/// app's `/status`, never from this report (SYNC-9-15).
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct RecoveryStatus {
    /// Requested authenticated generation.
    pub generation: u64,
    /// The generation's full Comet chain ID.
    pub chain_id: String,
    /// Fixed retained L2 start c.
    #[serde(rename = "origin_height")]
    pub start_height: u64,
    /// Fixed L1 recovery execution block R.
    pub recovery_l1_block: u64,
    /// Genesis time, R's timestamp.
    pub genesis_time: String,
    /// keccak256 of the exact genesis.json bytes; equal across honest operators.
    pub genesis_hash: B256,
    /// The generation record's `fallbackKeysHash` (slot 278 at `recover`).
    pub fallback_keys_hash: B256,
    /// The keys of that list, ascending: the genesis validators at power 1.
    #[serde(rename = "origin_keys")]
    pub generation_keys: Vec<ConsensusKey>,
    /// The generation record's `maxAnchorAge`, in seconds.
    pub max_anchor_age: u64,
    /// `minTotalStake` (slot 279) in the proof at R, for display only.
    pub min_total_stake: U256,
    /// Latest checkpoint height `prepare` observed on own finalized L1; not a runtime fact.
    pub observed_checkpoint_height: u64,
    /// Whether the given home holds this plan's genesis.json; absent without a home.
    pub installed: Option<bool>,
    /// Whether the given public key is one of [`Self::generation_keys`]; absent without a key.
    #[serde(rename = "local_key_is_origin_key")]
    pub local_key_is_generation_key: Option<bool>,
}

/// Summarizes `plan` offline. A home holding another genesis is a mismatch, not "not installed".
pub fn status(
    plan: &RecoveryPlan,
    home: Option<&Path>,
    local_key: Option<ConsensusKey>,
) -> Result<RecoveryStatus, RecoveryCommandError> {
    let witness = plan.validate()?;
    let word = |proof: &abci::AccountWitness, slot: u64| {
        proof
            .storage
            .iter()
            .find(|word| word.slot == inbox::slot(slot))
            .map(|word| word.value)
            .ok_or(RecoveryCommandError::PlanMismatch)
    };
    let observed_checkpoint_height: u64 =
        word(&witness.finalized_inbox, inbox::LAST_CHECKPOINT_HEIGHT)?
            .try_into()
            .map_err(|_| RecoveryCommandError::PlanMismatch)?;
    let min_total_stake = word(&witness.recovery_inbox, inbox::MIN_TOTAL_STAKE)?;
    let doc: abci::GenesisDoc =
        serde_json::from_slice(&plan.genesis).map_err(|_| RecoveryCommandError::PlanMismatch)?;
    // `validate` checked that the genesis validators are the list with the generation record's
    // hash.
    let generation_keys: Vec<_> =
        doc.validators.iter().map(|validator| validator.pub_key.0).collect();
    let installed = home
        .map(|home| {
            let genesis = home.join("config/genesis.json");
            if std::fs::symlink_metadata(&genesis).is_err() {
                return Ok(false);
            }
            let bytes = super::plan::read_bounded(&genesis, plan.genesis.len() as u64 + 1)
                .map_err(|_| RecoveryCommandError::PlanMismatch)?;
            if bytes != plan.genesis.as_ref() {
                return Err(RecoveryCommandError::PlanMismatch);
            }
            Ok(true)
        })
        .transpose()?;
    Ok(RecoveryStatus {
        generation: plan.recovery.generation,
        chain_id: doc.chain_id,
        start_height: plan.recovery.height,
        recovery_l1_block: plan.recovery.l1_number,
        genesis_time: doc.genesis_time,
        genesis_hash: keccak256(&plan.genesis),
        fallback_keys_hash: plan.recovery.fallback_keys_hash,
        local_key_is_generation_key: local_key.map(|key| generation_keys.contains(&key)),
        generation_keys,
        max_anchor_age: plan.recovery.max_anchor_age,
        min_total_stake,
        observed_checkpoint_height,
        installed,
    })
}

impl std::fmt::Display for RecoveryStatus {
    /// The text report, ending with the generation keys one per line.
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let installed = self.installed.map_or("unchecked", |yes| if yes { "yes" } else { "no" });
        writeln!(
            f,
            "Recovery plan: generation {}, chain_id {}, c={}, R={}, genesis_hash {}, observed checkpoint {}, installed {installed}",
            self.generation,
            self.chain_id,
            self.start_height,
            self.recovery_l1_block,
            self.genesis_hash,
            self.observed_checkpoint_height,
        )?;
        writeln!(f, "Generation record: maxAnchorAge {} s", self.max_anchor_age)?;
        if self.min_total_stake == U256::MAX {
            writeln!(f, "minTotalStake at R: 2^256-1 (no candidate is usable)")?;
        } else {
            writeln!(f, "minTotalStake at R: {}", self.min_total_stake)?;
        }
        let local = match self.local_key_is_generation_key {
            None => "local key unchecked",
            Some(true) => "local key is a generation key",
            Some(false) => "local key is not a generation key",
        };
        write!(
            f,
            "{} generation keys at power 1, fallback_keys_hash {}, {local}:",
            self.generation_keys.len(),
            self.fallback_keys_hash,
        )?;
        for key in &self.generation_keys {
            write!(f, "\n  {key}")?;
        }
        Ok(())
    }
}
